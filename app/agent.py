import itertools
import json
import os
import signal
import threading
import time
import uuid
from datetime import datetime, timezone

import boto3
from botocore.config import Config
from botocore.exceptions import ClientError

from models import BedrockConversation, NvidiaConversation

SUPPORT_CASES = {
    "case-001": {"customer": "Demo shop", "issue": "Duplicate invoice", "priority": "medium"},
    "case-002": {"customer": "Demo courier", "issue": "Stale shipment status", "priority": "low"},
    "case-003": {"customer": "Demo studio", "issue": "Duplicate contract", "priority": "high"},
}
INVENTORY = {
    "inventory-001": {"sku": "DEMO-CABLE", "on_hand": 4, "inbound": 3},
    "inventory-002": {"sku": "DEMO-STAND", "on_hand": 28, "inbound": 5},
    "inventory-003": {"sku": "DEMO-SLEEVE", "on_hand": 8, "inbound": 6},
}
REVIEW_GUIDE = {
    "instructions": "Summarize the synthetic issue, state its priority, and suggest one follow-up.",
}
REORDER_POLICY = {"reorder_below": 15, "target_quantity": 40}

REGION = os.environ.get("AWS_REGION", "us-east-1")
BUCKET = os.environ["LAB_BUCKET"]
TABLE = os.environ.get("LAB_TABLE", "aad-lab-cases")
WORKLOAD = os.environ.get("LAB_WORKLOAD", "ec2")
INTERVAL = int(os.environ.get("LAB_INTERVAL", "120"))
BEDROCK_MODEL = os.environ.get("BEDROCK_MODEL", "amazon.nova-lite-v1:0")
NVIDIA_MODEL = os.environ.get("NVIDIA_MODEL", "mistralai/mistral-large-4-1t-a52b")
GUIDE_KEY = "aad-lab/policies/review-guide.json"
POLICY_KEY = "aad-lab/policies/reorder-policy.json"

_config = Config(retries={"max_attempts": 4, "mode": "standard"})
dynamodb = boto3.client("dynamodb", region_name=REGION, config=_config)
s3 = boto3.client("s3", region_name=REGION, config=_config)
stop = threading.Event()


def log(event, **fields):
    print(json.dumps({"event": event, "workload": WORKLOAD, **fields}, default=str), flush=True)


def tool(description, **properties):
    return {
        "description": description,
        "parameters": {"type": "object", "properties": properties, "required": list(properties)},
    }


def now():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def to_attr(value):
    if isinstance(value, bool):
        return {"BOOL": value}
    if isinstance(value, (int, float)):
        return {"N": str(value)}
    return {"S": str(value)}


def from_item(item):
    out = {}
    for key, attr in item.items():
        (kind, value), = attr.items()
        out[key] = int(value) if kind == "N" else value
    return out


def seed_fixtures():
    for item_id, fields in {**SUPPORT_CASES, **INVENTORY}.items():
        item = {"id": {"S": item_id}, **{k: to_attr(v) for k, v in fields.items()}}
        try:
            dynamodb.put_item(TableName=TABLE, Item=item, ConditionExpression="attribute_not_exists(id)")
            log("fixture_seeded", item_id=item_id)
        except ClientError as error:
            if error.response["Error"]["Code"] != "ConditionalCheckFailedException":
                raise
    s3.put_object(Bucket=BUCKET, Key=GUIDE_KEY, Body=json.dumps(REVIEW_GUIDE).encode(),
                  ContentType="application/json")
    s3.put_object(Bucket=BUCKET, Key=POLICY_KEY, Body=json.dumps(REORDER_POLICY).encode(),
                  ContentType="application/json")
    log("fixtures_ready", table=TABLE, guide_key=GUIDE_KEY, policy_key=POLICY_KEY)


def get_item(item_id):
    response = dynamodb.get_item(TableName=TABLE, Key={"id": {"S": item_id}})
    if "Item" not in response:
        raise LookupError(f"{item_id} not found in {TABLE}")
    return from_item(response["Item"])


def get_json(key):
    return json.loads(s3.get_object(Bucket=BUCKET, Key=key)["Body"].read())


def first_call(calls, name):
    for _, call_name, arguments in calls:
        if call_name == name:
            return arguments
    raise ValueError(f"model did not call {name}")


# ---------------- EC2: support-ticket reviewer (Bedrock Nova Lite) ----------------
REVIEW_TOOLS = {
    "save_review": tool(
        "Save the review of one support case.",
        summary={"type": "string", "description": "One or two sentences describing the issue."},
        priority={"type": "string", "enum": ["low", "medium", "high"]},
        follow_up={"type": "string", "description": "One concrete follow-up action."},
    ),
}


def review_case(bedrock, case_id, run_id):
    case = get_item(case_id)
    guide = get_json(GUIDE_KEY)
    prompt = (
        f"{guide['instructions']}\n\nSupport case (synthetic test data):\n{json.dumps(case)}\n\n"
        "Call save_review exactly once."
    )
    started = time.time()
    calls, tokens_in, tokens_out = BedrockConversation(bedrock, BEDROCK_MODEL, prompt).ask(REVIEW_TOOLS)
    review = first_call(calls, "save_review")
    log("model_call", run_id=run_id, provider="bedrock", model=BEDROCK_MODEL,
        latency_ms=int((time.time() - started) * 1000), input_tokens=tokens_in, output_tokens=tokens_out)
    report = {
        "run_id": run_id, "case_id": case_id, "customer": case.get("customer"),
        "summary": review.get("summary"), "priority": review.get("priority") or case.get("priority"),
        "follow_up": review.get("follow_up"), "model": BEDROCK_MODEL, "created_at": now(),
    }
    key = f"aad-lab/reports/ec2/{case_id}/{run_id}.json"
    s3.put_object(Bucket=BUCKET, Key=key, Body=json.dumps(report, indent=2).encode(),
                  ContentType="application/json")
    log("review_saved", run_id=run_id, case_id=case_id, object_key=key, priority=report["priority"])


# ---------------- ECS: inventory planner (NVIDIA Mistral Large 4) ----------------
DECISION_TOOLS = {
    "record_decision": tool(
        "Record the reorder decision for one SKU.",
        decision={"type": "string", "enum": ["reorder", "hold"]},
        recommended_quantity={"type": "integer", "description": "Units to order; 0 when holding."},
        reason={"type": "string"},
    ),
}


def policy_decision(stock, policy):
    available = stock["on_hand"] + stock["inbound"]
    if available < policy["reorder_below"]:
        return "reorder", policy["target_quantity"] - available, available
    return "hold", 0, available


def plan_inventory(api_key, item_id, run_id):
    stock = get_item(item_id)
    policy = get_json(POLICY_KEY)
    expected, expected_qty, available = policy_decision(stock, policy)
    prompt = (
        "You plan stock for a synthetic demo warehouse.\n"
        f"Stock: {json.dumps({k: stock[k] for k in ('sku', 'on_hand', 'inbound')})}\n"
        f"Reorder policy: {json.dumps(policy)}\n"
        "Available = on_hand + inbound. If available is below reorder_below, decide 'reorder' and "
        "recommend target_quantity minus available; otherwise decide 'hold' with quantity 0. "
        "Call record_decision exactly once."
    )
    started = time.time()
    calls, tokens_in, tokens_out = NvidiaConversation(api_key, NVIDIA_MODEL, prompt).ask(DECISION_TOOLS)
    proposed = first_call(calls, "record_decision")
    log("model_call", run_id=run_id, provider="nvidia", model=NVIDIA_MODEL,
        latency_ms=int((time.time() - started) * 1000), input_tokens=tokens_in, output_tokens=tokens_out)
    decision, quantity = proposed.get("decision"), proposed.get("recommended_quantity")
    if (decision, quantity) != (expected, expected_qty):
        log("model_corrected", run_id=run_id, item_id=item_id, proposed_decision=decision,
            proposed_quantity=quantity, decision=expected, recommended_quantity=expected_qty)
        decision, quantity = expected, expected_qty
    dynamodb.update_item(
        TableName=TABLE,
        Key={"id": {"S": item_id}},
        UpdateExpression="SET decision = :d, recommended_quantity = :q, available = :a, "
                         "decision_run_id = :r, decided_at = :t, decision_model = :m",
        ExpressionAttributeValues={
            ":d": {"S": decision}, ":q": {"N": str(quantity)}, ":a": {"N": str(available)},
            ":r": {"S": run_id}, ":t": {"S": now()}, ":m": {"S": NVIDIA_MODEL},
        },
    )
    log("inventory_decision_saved", run_id=run_id, item_id=item_id, sku=stock["sku"],
        available=available, decision=decision, recommended_quantity=quantity,
        reason=proposed.get("reason"))


def main():
    signal.signal(signal.SIGTERM, lambda *_: stop.set())
    signal.signal(signal.SIGINT, lambda *_: stop.set())
    if WORKLOAD == "ec2":
        bedrock = boto3.client("bedrock-runtime", region_name=REGION, config=_config)
        targets, work = itertools.cycle(SUPPORT_CASES), lambda target, run: review_case(bedrock, target, run)
    elif WORKLOAD == "ecs":
        api_key = os.environ["NVIDIA_API_KEY"].strip()
        targets, work = itertools.cycle(INVENTORY), lambda target, run: plan_inventory(api_key, target, run)
    else:
        raise SystemExit(f"unknown LAB_WORKLOAD {WORKLOAD!r}")

    log("agent_started", bucket=BUCKET, table=TABLE, interval_seconds=INTERVAL)
    while not stop.is_set():
        try:
            seed_fixtures()
            break
        except Exception as error:
            log("run_error", stage="seed", error=f"{type(error).__name__}: {error}")
            stop.wait(30)

    for target in targets:
        if stop.is_set():
            break
        run_id = uuid.uuid4().hex[:12]
        log("run_started", run_id=run_id, target=target)
        try:
            work(target, run_id)
        except Exception as error:
            log("run_error", run_id=run_id, target=target, error=f"{type(error).__name__}: {error}")
        stop.wait(INTERVAL)
    log("agent_stopped")


if __name__ == "__main__":
    main()
