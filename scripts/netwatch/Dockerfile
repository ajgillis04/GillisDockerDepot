FROM python:3.13.9-alpine
RUN apk add --no-cache openssh-client
COPY netwatch.py /app/netwatch.py
USER 1000:1000
CMD ["python3", "-u", "/app/netwatch.py"]
