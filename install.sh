#!/data/data/com.termux/files/usr/bin/bash
# install.sh — Install deps, setup DB, migrate, jalankan BlackLearn
set -e

BASE="$HOME/django-api/BlackLearn"
VENV="$BASE/.venv"
PGDATA="$PREFIX/var/lib/postgresql"

cd "$BASE"
echo "========================================"
echo "  BlackLearn Install & Run"
echo "  Dir: $BASE"
echo "========================================"

# ── Cek Python ──────────────────────────────────────────────────────────────
echo ""
echo "[1/7] Mengecek Python..."
python3 --version || { echo "ERROR: Python tidak ditemukan. Jalankan: pkg install python"; exit 1; }

# ── Virtual environment ──────────────────────────────────────────────────────
echo "[2/7] Virtual environment..."
if [ ! -d "$VENV" ]; then
  python3 -m venv "$VENV"
  echo "  Dibuat: $VENV"
else
  echo "  Sudah ada."
fi
source "$VENV/bin/activate"
pip install --upgrade pip --quiet

# ── Install Python packages ──────────────────────────────────────────────────
echo "[3/7] Install Python packages..."
echo "  (Ini bisa 5-10 menit di Termux...)"

# Install satu per satu untuk error handling lebih baik
pip install --quiet Django==5.0.6
pip install --quiet djangorestframework==3.15.2
pip install --quiet django-environ==0.11.2
pip install --quiet django-cors-headers==4.4.0
pip install --quiet psycopg2-binary==2.9.9
pip install --quiet djangorestframework-simplejwt==5.3.1
pip install --quiet django-axes==6.5.0
pip install --quiet django-guardian==2.4.0
pip install --quiet pyotp==2.9.0
pip install --quiet cryptography==42.0.8
pip install --quiet channels==4.1.0
pip install --quiet channels-redis==4.2.0
pip install --quiet daphne==4.1.2
pip install --quiet redis==5.0.7
pip install --quiet django-redis==5.4.0
pip install --quiet celery==5.4.0
pip install --quiet drf-spectacular==0.27.2
pip install --quiet drf-nested-routers==0.94.1
pip install --quiet django-csp==3.8
pip install --quiet whitenoise==6.7.0
pip install --quiet django-allauth==0.63.6
pip install --quiet fido2==1.1.3 || echo "  WARN: fido2 gagal, skip (opsional)"
pip install --quiet Pillow==10.4.0 || echo "  WARN: Pillow gagal, skip"

echo "  Packages terinstall."

# ── PostgreSQL ───────────────────────────────────────────────────────────────
echo "[4/7] PostgreSQL..."

# Install jika belum
which pg_ctl > /dev/null 2>&1 || pkg install -y postgresql

# Init database
if [ ! -d "$PGDATA" ]; then
  echo "  Inisialisasi database pertama kali..."
  initdb "$PGDATA"
fi

# Start postgres
if ! pg_ctl -D "$PGDATA" status > /dev/null 2>&1; then
  pg_ctl -D "$PGDATA" -l "$HOME/postgres.log" start
  sleep 3
  echo "  PostgreSQL started."
else
  echo "  PostgreSQL sudah jalan."
fi

# Buat user dan database
echo "  Setup user & database..."
psql -U "$(whoami)" postgres << 'SQLEOF' 2>/dev/null || true
DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'blacklearn') THEN
    CREATE USER blacklearn WITH PASSWORD 'blacklearn123';
  END IF;
END$$;

SELECT 'CREATE DATABASE blacklearn OWNER blacklearn'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'blacklearn')\gexec

GRANT ALL PRIVILEGES ON DATABASE blacklearn TO blacklearn;
SQLEOF
echo "  Database siap."

# ── Redis ────────────────────────────────────────────────────────────────────
echo "[5/7] Redis..."
which redis-server > /dev/null 2>&1 || pkg install -y redis

if ! redis-cli ping > /dev/null 2>&1; then
  redis-server --daemonize yes --logfile "$HOME/redis.log"
  sleep 2
  echo "  Redis started."
else
  echo "  Redis sudah jalan."
fi

# ── Django setup ──────────────────────────────────────────────────────────────
echo "[6/7] Django migrations & setup..."
export DJANGO_SETTINGS_MODULE=config.settings.development
export PYTHONPATH="$BASE:$PYTHONPATH"

# Collect static
python manage.py migrate --noinput

echo ""
echo "  Buat superuser? (y/n)"
read -r CREATE_SU
if [ "$CREATE_SU" = "y" ] || [ "$CREATE_SU" = "Y" ]; then
  python manage.py createsuperuser
fi

# ── Run server ────────────────────────────────────────────────────────────────
echo "[7/7] Menjalankan server..."
echo ""
echo "  ┌─────────────────────────────────────┐"
echo "  │  BlackLearn berjalan di:            │"
echo "  │  http://localhost:8000              │"
echo "  │  http://localhost:8000/api/docs/    │"
echo "  │  http://localhost:8000/admin/       │"
echo "  └─────────────────────────────────────┘"
echo ""
echo "  Tekan Ctrl+C untuk berhenti."
echo ""

daphne -b 0.0.0.0 -p 8000 config.asgi:application
