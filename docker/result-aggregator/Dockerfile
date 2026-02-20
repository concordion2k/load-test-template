# Result Aggregator Docker Image
FROM python:3.11-slim

WORKDIR /app

RUN pip install --no-cache-dir boto3

COPY index.py /app/index.py
COPY run.py /app/run.py
COPY entrypoint.sh /entrypoint.sh

RUN chmod +x /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
