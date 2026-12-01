FROM public.ecr.aws/docker/library/python:3.12-slim
WORKDIR /app
RUN pip install --no-cache-dir boto3==1.40.45
COPY agent.py models.py ./
USER 10001:10001
CMD ["python", "-u", "agent.py"]
