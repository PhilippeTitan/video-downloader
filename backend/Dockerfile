FROM python:3.12-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
    ffmpeg nodejs npm curl ca-certificates unzip \
  && rm -rf /var/lib/apt/lists/*

# deno for yt-dlp-ejs solver
RUN curl -fsSL https://deno.land/install.sh | DENO_INSTALL=/usr/local sh

RUN pip install --no-cache-dir yt-dlp fastapi uvicorn[standard] requests

WORKDIR /app
COPY main.py .

ENV PORT=10000
EXPOSE 10000
CMD ["sh", "-c", "uvicorn main:app --host 0.0.0.0 --port ${PORT:-10000}"]
