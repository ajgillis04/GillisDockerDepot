FROM python:3.13.9-alpine
RUN apk add --no-cache openssh-client && adduser -D -u 1000 netwatch
COPY netwatch.py /app/netwatch.py
USER netwatch
CMD ["python3", "-u", "/app/netwatch.py"]
