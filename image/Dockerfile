FROM php:8.3-apache

RUN apt-get update && apt-get install -y --no-install-recommends \
    python3 \
    python3-pip \
    python3-venv \
    && rm -rf /var/lib/apt/lists/*

RUN pip3 install --no-cache-dir --break-system-packages \
    streamlit \
    opensearch-py \
    requests

ARG CACHEBUST=1
COPY image/index.php /var/www/html/index.php
COPY py/streamlit/app.py /app/app.py
COPY py/streamlit/assets/qr-code.png /app/assets/qr-code.png

EXPOSE 80 8501

CMD ["sh", "-c", "streamlit run /app/app.py --server.port=8501 --server.address=0.0.0.0 & exec apache2-foreground"]