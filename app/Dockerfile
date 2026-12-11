FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

# アプリ専用の非 root ユーザーを作り、ログ置き場をそのユーザーだけが読み書きできる権限にする
RUN groupadd --system --gid 10001 labapp \
 && useradd --system --uid 10001 --gid labapp --no-create-home --shell /usr/sbin/nologin labapp \
 && mkdir -p /var/log/lab_app \
 && chown labapp:labapp /var/log/lab_app \
 && chmod 0700 /var/log/lab_app

COPY main.py .

USER 10001:10001
EXPOSE 8000
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000"]
