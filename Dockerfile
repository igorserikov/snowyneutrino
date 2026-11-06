FROM python:3.12-slim
ARG TERRAFORM_VERSION=1.11.4
WORKDIR /app
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl unzip \
    && case "$(dpkg --print-architecture)" in \
         amd64) TF_ARCH=amd64 ;; \
         arm64) TF_ARCH=arm64 ;; \
         *) echo "Unsupported architecture" >&2; exit 1 ;; \
       esac \
    && curl -fsSLo /tmp/terraform.zip "https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_linux_${TF_ARCH}.zip" \
    && unzip /tmp/terraform.zip -d /usr/local/bin \
    && rm -f /tmp/terraform.zip \
    && apt-get purge -y --auto-remove curl unzip \
    && rm -rf /var/lib/apt/lists/*
COPY pyproject.toml README.md ./
COPY snowtrino ./snowtrino
COPY templates ./templates
COPY static ./static
COPY alembic.ini ./
COPY alembic ./alembic
RUN pip install --no-cache-dir .
EXPOSE 8000
CMD ["uvicorn", "snowtrino.main:app", "--host", "0.0.0.0", "--port", "8000"]
