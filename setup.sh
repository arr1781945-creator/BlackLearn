#!/data/data/com.termux/files/usr/bin/bash
# setup.sh — Tulis SEMUA file BlackLearn dari nol, install deps, migrate, jalankan
# Jalankan dari: ~/django-api/BlackLearn/
set -e
BASE="$HOME/django-api/BlackLearn"
cd "$BASE"

echo "========================================"
echo "  BlackLearn Full Setup"
echo "========================================"

# ── 1. Buat struktur folder ─────────────────────────────────────────────────
echo ""
echo "[STEP 1] Membuat struktur folder..."
mkdir -p config/settings
mkdir -p apps/{accounts,courses,crypto,storage,realtime}
mkdir -p apps/accounts/migrations
mkdir -p apps/courses/migrations
mkdir -p apps/crypto/migrations
mkdir -p apps/storage/migrations
mkdir -p apps/realtime/migrations
mkdir -p frontend/src/{components,hooks,pages}
mkdir -p docker/postgres docker/ssl docker/secrets
mkdir -p templates staticfiles media

# ── 2. __init__.py files ────────────────────────────────────────────────────
echo "[STEP 2] Init files..."
for d in apps apps/accounts apps/courses apps/crypto apps/storage apps/realtime \
          apps/accounts/migrations apps/courses/migrations apps/crypto/migrations \
          apps/storage/migrations apps/realtime/migrations config config/settings; do
  touch "$d/__init__.py"
done

# ── 3. manage.py ────────────────────────────────────────────────────────────
cat > manage.py << 'EOF'
#!/usr/bin/env python
import os, sys
def main():
    os.environ.setdefault('DJANGO_SETTINGS_MODULE', 'config.settings.development')
    try:
        from django.core.management import execute_from_command_line
    except ImportError as exc:
        raise ImportError("Couldn't import Django.") from exc
    execute_from_command_line(sys.argv)
if __name__ == '__main__':
    main()
EOF

# ── 4. requirements.txt ─────────────────────────────────────────────────────
cat > requirements.txt << 'EOF'
Django==5.0.6
djangorestframework==3.15.2
django-environ==0.11.2
django-cors-headers==4.4.0
psycopg2-binary==2.9.9
django-allauth==0.63.6
djangorestframework-simplejwt==5.3.1
django-axes==6.5.0
django-guardian==2.4.0
pyotp==2.9.0
fido2==1.1.3
cryptography==42.0.8
channels==4.1.0
channels-redis==4.2.0
daphne==4.1.2
redis==5.0.7
django-redis==5.4.0
Pillow==10.4.0
celery==5.4.0
drf-spectacular==0.27.2
drf-nested-routers==0.94.1
django-csp==3.8
django-ratelimit==4.1.0
PyJWT==2.8.0
gunicorn==22.0.0
whitenoise==6.7.0
EOF

# ── 5. .env ─────────────────────────────────────────────────────────────────
if [ ! -f ".env" ]; then
  SK=$(python3 -c "import secrets; print(secrets.token_urlsafe(50))")
  JK=$(python3 -c "import secrets; print(secrets.token_urlsafe(40))")
  cat > .env << ENVEOF
SECRET_KEY=$SK
JWT_SIGNING_KEY=$JK
DEBUG=True
ALLOWED_HOSTS=localhost,127.0.0.1,0.0.0.0
DATABASE_URL=postgresql://blacklearn:blacklearn123@localhost:5432/blacklearn
REDIS_URL=redis://localhost:6379/0
IPFS_HOST=/ip4/127.0.0.1/tcp/5001
EMAIL_HOST=localhost
EMAIL_PORT=587
EMAIL_HOST_USER=
EMAIL_HOST_PASSWORD=
DEFAULT_FROM_EMAIL=noreply@blacklearn.io
CORS_ALLOWED_ORIGINS=http://localhost:3000,http://localhost:5173
ENVEOF
  echo "  .env dibuat dengan key random"
fi

# ── 6. config/celery.py ─────────────────────────────────────────────────────
cat > config/celery.py << 'EOF'
import os
from celery import Celery
os.environ.setdefault('DJANGO_SETTINGS_MODULE', 'config.settings.base')
app = Celery('blacklearn')
app.config_from_object('django.conf:settings', namespace='CELERY')
app.autodiscover_tasks()
EOF

# ── 7. config/__init__.py (import celery) ───────────────────────────────────
cat > config/__init__.py << 'EOF'
from .celery import app as celery_app
__all__ = ('celery_app',)
EOF

# ── 8. config/wsgi.py ───────────────────────────────────────────────────────
cat > config/wsgi.py << 'EOF'
import os
from django.core.wsgi import get_wsgi_application
os.environ.setdefault('DJANGO_SETTINGS_MODULE', 'config.settings.base')
application = get_wsgi_application()
EOF

# ── 9. config/asgi.py ───────────────────────────────────────────────────────
cat > config/asgi.py << 'EOF'
import os
from django.core.asgi import get_asgi_application
from channels.routing import ProtocolTypeRouter, URLRouter
from channels.security.websocket import AllowedHostsOriginValidator
os.environ.setdefault('DJANGO_SETTINGS_MODULE', 'config.settings.base')
django_asgi_app = get_asgi_application()
from apps.realtime.routing import websocket_urlpatterns
from apps.realtime.middleware import JWTAuthMiddlewareStack
application = ProtocolTypeRouter({
    'http': django_asgi_app,
    'websocket': AllowedHostsOriginValidator(
        JWTAuthMiddlewareStack(URLRouter(websocket_urlpatterns))
    ),
})
EOF

# ── 10. config/urls.py ──────────────────────────────────────────────────────
cat > config/urls.py << 'EOF'
from django.contrib import admin
from django.urls import path, include
from django.conf import settings
from django.conf.urls.static import static
from drf_spectacular.views import SpectacularAPIView, SpectacularSwaggerView

urlpatterns = [
    path('admin/', admin.site.urls),
    path('api/v1/accounts/', include('apps.accounts.urls')),
    path('api/v1/courses/', include('apps.courses.urls')),
    path('api/v1/storage/', include('apps.storage.urls')),
    path('api/v1/crypto/', include('apps.crypto.urls')),
    path('accounts/', include('allauth.urls')),
    path('api/schema/', SpectacularAPIView.as_view(), name='schema'),
    path('api/docs/', SpectacularSwaggerView.as_view(url_name='schema'), name='swagger-ui'),
]
if settings.DEBUG:
    urlpatterns += static(settings.MEDIA_URL, document_root=settings.MEDIA_ROOT)
EOF

# ── 11. config/settings/base.py ─────────────────────────────────────────────
cat > config/settings/base.py << 'EOF'
import environ
from pathlib import Path
from datetime import timedelta

BASE_DIR = Path(__file__).resolve().parent.parent.parent
env = environ.Env(DEBUG=(bool, False), ALLOWED_HOSTS=(list, []))
environ.Env.read_env(BASE_DIR / '.env')

SECRET_KEY = env('SECRET_KEY')
DEBUG = env('DEBUG')
ALLOWED_HOSTS = env('ALLOWED_HOSTS')

INSTALLED_APPS = [
    'django.contrib.admin',
    'django.contrib.auth',
    'django.contrib.contenttypes',
    'django.contrib.sessions',
    'django.contrib.messages',
    'django.contrib.staticfiles',
    'django.contrib.sites',
    'rest_framework',
    'rest_framework_simplejwt',
    'rest_framework_simplejwt.token_blacklist',
    'corsheaders',
    'allauth',
    'allauth.account',
    'allauth.socialaccount',
    'axes',
    'guardian',
    'csp',
    'channels',
    'drf_spectacular',
    'apps.accounts',
    'apps.courses',
    'apps.crypto',
    'apps.storage',
    'apps.realtime',
]

MIDDLEWARE = [
    'django.middleware.security.SecurityMiddleware',
    'whitenoise.middleware.WhiteNoiseMiddleware',
    'corsheaders.middleware.CorsMiddleware',
    'django.contrib.sessions.middleware.SessionMiddleware',
    'django.middleware.common.CommonMiddleware',
    'django.middleware.csrf.CsrfViewMiddleware',
    'django.contrib.auth.middleware.AuthenticationMiddleware',
    'django.contrib.messages.middleware.MessageMiddleware',
    'django.middleware.clickjacking.XFrameOptionsMiddleware',
    'axes.middleware.AxesMiddleware',
    'allauth.account.middleware.AccountMiddleware',
    'apps.accounts.middleware.SessionBindingMiddleware',
    'csp.middleware.CSPMiddleware',
]

ROOT_URLCONF = 'config.urls'
WSGI_APPLICATION = 'config.wsgi.application'
ASGI_APPLICATION = 'config.asgi.application'

TEMPLATES = [{
    'BACKEND': 'django.template.backends.django.DjangoTemplates',
    'DIRS': [BASE_DIR / 'templates'],
    'APP_DIRS': True,
    'OPTIONS': {'context_processors': [
        'django.template.context_processors.debug',
        'django.template.context_processors.request',
        'django.contrib.auth.context_processors.auth',
        'django.contrib.messages.context_processors.messages',
    ]},
}]

DATABASES = {
    'default': env.db('DATABASE_URL',
        default='postgresql://blacklearn:blacklearn123@localhost:5432/blacklearn')
}

CACHES = {
    'default': {
        'BACKEND': 'django_redis.cache.RedisCache',
        'LOCATION': env('REDIS_URL', default='redis://localhost:6379/0'),
        'OPTIONS': {'CLIENT_CLASS': 'django_redis.client.DefaultClient'},
    }
}

CHANNEL_LAYERS = {
    'default': {
        'BACKEND': 'channels_redis.core.RedisChannelLayer',
        'CONFIG': {'hosts': [env('REDIS_URL', default='redis://localhost:6379/0')]},
    }
}

AUTH_USER_MODEL = 'accounts.User'
SITE_ID = 1

AUTHENTICATION_BACKENDS = [
    'axes.backends.AxesStandaloneBackend',
    'apps.accounts.backends.FIDOBackend',
    'apps.accounts.backends.Dilithium3Backend',
    'allauth.account.auth_backends.AuthenticationBackend',
    'django.contrib.auth.backends.ModelBackend',
    'guardian.backends.ObjectPermissionBackend',
]

AUTH_PASSWORD_VALIDATORS = [
    {'NAME': 'django.contrib.auth.password_validation.UserAttributeSimilarityValidator'},
    {'NAME': 'django.contrib.auth.password_validation.MinimumLengthValidator',
     'OPTIONS': {'min_length': 12}},
    {'NAME': 'django.contrib.auth.password_validation.CommonPasswordValidator'},
    {'NAME': 'django.contrib.auth.password_validation.NumericPasswordValidator'},
]

LANGUAGE_CODE = 'en-us'
TIME_ZONE = 'UTC'
USE_I18N = True
USE_TZ = True

STATIC_URL = '/static/'
STATIC_ROOT = BASE_DIR / 'staticfiles'
STATICFILES_DIRS = []
MEDIA_URL = '/media/'
MEDIA_ROOT = BASE_DIR / 'media'
DEFAULT_AUTO_FIELD = 'django.db.models.BigAutoField'

REST_FRAMEWORK = {
    'DEFAULT_AUTHENTICATION_CLASSES': [
        'rest_framework_simplejwt.authentication.JWTAuthentication',
    ],
    'DEFAULT_PERMISSION_CLASSES': [
        'rest_framework.permissions.IsAuthenticated',
    ],
    'DEFAULT_SCHEMA_CLASS': 'drf_spectacular.openapi.AutoSchema',
    'DEFAULT_THROTTLE_CLASSES': [
        'rest_framework.throttling.AnonRateThrottle',
        'rest_framework.throttling.UserRateThrottle',
    ],
    'DEFAULT_THROTTLE_RATES': {'anon': '100/day', 'user': '1000/day'},
}

SIMPLE_JWT = {
    'ACCESS_TOKEN_LIFETIME': timedelta(minutes=15),
    'REFRESH_TOKEN_LIFETIME': timedelta(days=7),
    'ROTATE_REFRESH_TOKENS': True,
    'BLACKLIST_AFTER_ROTATION': True,
    'UPDATE_LAST_LOGIN': True,
    'ALGORITHM': 'HS256',
    'SIGNING_KEY': env('JWT_SIGNING_KEY', default=SECRET_KEY),
    'AUTH_HEADER_TYPES': ('Bearer',),
    'USER_ID_FIELD': 'id',
    'USER_ID_CLAIM': 'user_id',
}

ACCOUNT_EMAIL_REQUIRED = True
ACCOUNT_AUTHENTICATION_METHOD = 'email'
ACCOUNT_EMAIL_VERIFICATION = 'none'
ACCOUNT_USERNAME_REQUIRED = False

AXES_FAILURE_LIMIT = 5
AXES_COOLOFF_TIME = timedelta(minutes=30)
AXES_LOCK_OUT_AT_FAILURE = True
AXES_RESET_ON_SUCCESS = True

SECURE_CONTENT_TYPE_NOSNIFF = True
X_FRAME_OPTIONS = 'DENY'
SECURE_REFERRER_POLICY = 'strict-origin-when-cross-origin'

CSP_DEFAULT_SRC = ("'self'",)
CSP_SCRIPT_SRC = ("'self'", "'unsafe-inline'", "'unsafe-eval'")
CSP_STYLE_SRC = ("'self'", "'unsafe-inline'")
CSP_IMG_SRC = ("'self'", "data:", "blob:")
CSP_CONNECT_SRC = ("'self'", "wss:", "ws:")

CORS_ALLOWED_ORIGINS = env.list('CORS_ALLOWED_ORIGINS',
    default=['http://localhost:3000', 'http://localhost:5173'])
CORS_ALLOW_CREDENTIALS = True

IPFS_HOST = env('IPFS_HOST', default='/ip4/127.0.0.1/tcp/5001')
KDF_ITERATIONS = 100000

EMAIL_BACKEND = 'django.core.mail.backends.console.EmailBackend'
CELERY_BROKER_URL = env('REDIS_URL', default='redis://localhost:6379/0')
CELERY_RESULT_BACKEND = env('REDIS_URL', default='redis://localhost:6379/0')
CELERY_ACCEPT_CONTENT = ['json']
CELERY_TASK_SERIALIZER = 'json'

SPECTACULAR_SETTINGS = {
    'TITLE': 'BlackLearn API',
    'DESCRIPTION': 'Privacy-first encrypted LMS',
    'VERSION': '1.0.0',
}

LOGGING = {
    'version': 1,
    'disable_existing_loggers': False,
    'handlers': {'console': {'class': 'logging.StreamHandler'}},
    'root': {'handlers': ['console'], 'level': 'INFO'},
}
EOF

# ── 12. config/settings/development.py ──────────────────────────────────────
cat > config/settings/development.py << 'EOF'
from .base import *
DEBUG = True
ALLOWED_HOSTS = ['*']
SECURE_SSL_REDIRECT = False
SESSION_COOKIE_SECURE = False
CSRF_COOKIE_SECURE = False
AXES_FAILURE_LIMIT = 100
ACCOUNT_EMAIL_VERIFICATION = 'none'
EOF

# ── 13. config/settings/production.py ───────────────────────────────────────
cat > config/settings/production.py << 'EOF'
from .base import *
DEBUG = False
SECURE_SSL_REDIRECT = True
SESSION_COOKIE_SECURE = True
CSRF_COOKIE_SECURE = True
SECURE_HSTS_SECONDS = 31536000
SECURE_HSTS_INCLUDE_SUBDOMAINS = True
EOF

echo "[STEP 3] File konfigurasi selesai."

# ── 14. Apps configs ─────────────────────────────────────────────────────────
echo "[STEP 4] App configs..."

cat > apps/accounts/apps.py << 'EOF'
from django.apps import AppConfig
class AccountsConfig(AppConfig):
    default_auto_field = 'django.db.models.BigAutoField'
    name = 'apps.accounts'
EOF

cat > apps/courses/apps.py << 'EOF'
from django.apps import AppConfig
class CoursesConfig(AppConfig):
    default_auto_field = 'django.db.models.BigAutoField'
    name = 'apps.courses'
EOF

cat > apps/crypto/apps.py << 'EOF'
from django.apps import AppConfig
class CryptoConfig(AppConfig):
    default_auto_field = 'django.db.models.BigAutoField'
    name = 'apps.crypto'
EOF

cat > apps/storage/apps.py << 'EOF'
from django.apps import AppConfig
class StorageConfig(AppConfig):
    default_auto_field = 'django.db.models.BigAutoField'
    name = 'apps.storage'
EOF

cat > apps/realtime/apps.py << 'EOF'
from django.apps import AppConfig
class RealtimeConfig(AppConfig):
    default_auto_field = 'django.db.models.BigAutoField'
    name = 'apps.realtime'
EOF

# ── 15. Pindahkan file yang sudah ada ke tempat yang benar ──────────────────
echo "[STEP 5] Reorganisasi file existing..."

move_file() {
  [ -f "$BASE/$1" ] && mv "$BASE/$1" "$BASE/$2" && echo "  Moved: $1 -> $2" || true
}

move_file "kyber.py"            "apps/crypto/kyber.py"
move_file "dilithium.py"        "apps/crypto/dilithium.py"
move_file "zk.py"              "apps/crypto/zk.py"
move_file "models.py"          "apps/accounts/models.py"
move_file "consumers.py"       "apps/realtime/consumers.py"
move_file "useE2EE.js"         "frontend/src/hooks/useE2EE.js"
move_file "useWebSocket.js"    "frontend/src/hooks/useWebSocket.js"
move_file "CryptoUploader.jsx" "frontend/src/components/CryptoUploader.jsx"
move_file "LiveRoom.jsx"       "frontend/src/components/LiveRoom.jsx"
move_file "MFASetup.jsx"       "frontend/src/components/MFASetup.jsx"
move_file "docker-compose.yml" "docker/docker-compose.yml"
move_file "nginx.conf"         "docker/nginx.conf"
move_file "Dockerfile"         "docker/Dockerfile"

echo "[STEP 6] Membuat file source yang belum ada..."
# File-file ini ditulis langsung via Python script terpisah
python3 "$BASE/write_source_files.py"

echo ""
echo "========================================"
echo "  Struktur selesai! Sekarang install..."
echo "========================================"
EOF

# ── write_source_files.py — ditulis oleh setup.sh ────────────────────────
cat > write_source_files.py << 'PYEOF'
"""Menulis semua source file Python/JS yang belum ada."""
import os

BASE = os.path.expanduser("~/django-api/BlackLearn")

files = {}

# ── accounts/utils.py ──────────────────────────────────────────────────────
files["apps/accounts/utils.py"] = '''
import hashlib, secrets, string
from typing import List

def get_client_ip(request) -> str:
    x = request.META.get("HTTP_X_FORWARDED_FOR")
    return x.split(",")[0].strip() if x else request.META.get("REMOTE_ADDR", "")

def generate_backup_codes(count=10) -> List[str]:
    alpha = string.ascii_uppercase + string.digits
    return [f"{''.join(secrets.choice(alpha) for _ in range(5))}-{''.join(secrets.choice(alpha) for _ in range(5))}" for _ in range(count)]

def hash_backup_codes(codes):
    return [hashlib.sha256(c.encode()).hexdigest() for c in codes]

def axes_lockout_handler(request, credentials, *args, **kwargs):
    from django.http import JsonResponse
    return JsonResponse({"error": "Account locked. Try again later."}, status=429)

def custom_exception_handler(exc, context):
    from rest_framework.views import exception_handler
    response = exception_handler(exc, context)
    if response is not None:
        response.data = {k: v for k, v in {"error": response.data if not isinstance(response.data, dict) else None, "errors": response.data if isinstance(response.data, dict) else None, "status_code": response.status_code}.items() if v is not None}
    return response
'''

# ── accounts/serializers.py ────────────────────────────────────────────────
files["apps/accounts/serializers.py"] = '''
from rest_framework import serializers
from django.contrib.auth.password_validation import validate_password
from .models import User, MFADevice

class UserRegistrationSerializer(serializers.ModelSerializer):
    password = serializers.CharField(write_only=True, min_length=12)
    password_confirm = serializers.CharField(write_only=True)
    class Meta:
        model = User
        fields = ["email", "display_name", "password", "password_confirm"]
    def validate_email(self, v):
        return v.lower().strip()
    def validate(self, data):
        if data["password"] != data["password_confirm"]:
            raise serializers.ValidationError("Passwords do not match")
        validate_password(data["password"])
        return data
    def create(self, validated_data):
        validated_data.pop("password_confirm")
        pw = validated_data.pop("password")
        user = User(**validated_data)
        user.set_password(pw)
        user.save()
        return user

class UserSerializer(serializers.ModelSerializer):
    class Meta:
        model = User
        fields = ["id","email","display_name","role","mfa_enabled","email_verified","created_at"]
        read_only_fields = ["id","email","role","created_at"]

class MFASetupSerializer(serializers.Serializer):
    device_type = serializers.ChoiceField(choices=["totp","fido2","dilithium"])
    name = serializers.CharField(max_length=100, default="My Device")

class MFAVerifySerializer(serializers.Serializer):
    mfa_token = serializers.CharField()
    code = serializers.CharField(required=False)
    method = serializers.ChoiceField(choices=["totp","backup","fido2"])

class FIDO2RegistrationSerializer(serializers.Serializer):
    credential = serializers.CharField()
    name = serializers.CharField(max_length=100, default="Security Key")
'''

# ── accounts/urls.py ───────────────────────────────────────────────────────
files["apps/accounts/urls.py"] = '''
from django.urls import path
from rest_framework_simplejwt.views import TokenRefreshView
from . import views
urlpatterns = [
    path("register/", views.RegisterView.as_view(), name="register"),
    path("login/", views.LoginView.as_view(), name="login"),
    path("logout/", views.LogoutView.as_view(), name="logout"),
    path("token/refresh/", TokenRefreshView.as_view(), name="token-refresh"),
    path("mfa/verify/", views.MFAVerifyView.as_view(), name="mfa-verify"),
    path("mfa/totp/setup/", views.TOTPSetupView.as_view(), name="totp-setup"),
    path("mfa/fido2/register/begin/", views.FIDO2RegisterBeginView.as_view()),
    path("mfa/fido2/register/complete/", views.FIDO2RegisterCompleteView.as_view()),
    path("me/", views.UserMeView.as_view(), name="user-me"),
]
'''

# ── accounts/middleware.py ─────────────────────────────────────────────────
files["apps/accounts/middleware.py"] = '''
import hashlib
import logging
logger = logging.getLogger(__name__)

def _get_client_ip(request):
    x = request.META.get("HTTP_X_FORWARDED_FOR")
    return x.split(",")[0].strip() if x else request.META.get("REMOTE_ADDR","")

def _fingerprint(request):
    raw = f"{_get_client_ip(request)}:{request.META.get('HTTP_USER_AGENT','')}"
    return hashlib.sha256(raw.encode()).hexdigest()

class SessionBindingMiddleware:
    def __init__(self, get_response):
        self.get_response = get_response
    def __call__(self, request):
        request.session_fingerprint = _fingerprint(request)
        request.client_ip = _get_client_ip(request)
        return self.get_response(request)
'''

# ── accounts/admin.py ─────────────────────────────────────────────────────
files["apps/accounts/admin.py"] = '''
from django.contrib import admin
from django.contrib.auth.admin import UserAdmin as Base
from .models import User, AuditLog, UserKeyPair, MFADevice

@admin.register(User)
class UserAdmin(Base):
    list_display = ("email","display_name","role","is_active","mfa_enabled","created_at")
    list_filter = ("role","is_active","mfa_enabled","is_deleted")
    search_fields = ("email","display_name")
    ordering = ("-created_at",)
    fieldsets = (
        (None, {"fields": ("email","password")}),
        ("Info", {"fields": ("display_name","role","is_active","is_staff","mfa_enabled")}),
    )
    add_fieldsets = ((None,{"classes":("wide",),"fields":("email","display_name","role","password1","password2")}),)

@admin.register(AuditLog)
class AuditLogAdmin(admin.ModelAdmin):
    list_display = ("action","user","status","ip_address","created_at")
    readonly_fields = [f.name for f in AuditLog._meta.fields]
    def has_add_permission(self,r): return False
    def has_change_permission(self,r,o=None): return False
    def has_delete_permission(self,r,o=None): return False
'''

# ── courses/admin.py ──────────────────────────────────────────────────────
files["apps/courses/admin.py"] = '''
from django.contrib import admin
from .models import Course, Module, Enrollment

@admin.register(Course)
class CourseAdmin(admin.ModelAdmin):
    list_display = ("id","instructor","status","is_public","created_at")
    list_filter = ("status","is_public","is_deleted")
    readonly_fields = ("id","created_at","updated_at","published_at")

@admin.register(Enrollment)
class EnrollmentAdmin(admin.ModelAdmin):
    list_display = ("student","course","is_active","enrolled_at")
    list_filter = ("is_active",)
    readonly_fields = ("id","enrolled_at")
'''

# ── courses/urls.py ────────────────────────────────────────────────────────
files["apps/courses/urls.py"] = '''
from django.urls import path, include
from rest_framework_nested import routers
from . import views

router = routers.SimpleRouter()
router.register("", views.CourseViewSet, basename="course")

courses_router = routers.NestedSimpleRouter(router, "", lookup="course")
courses_router.register("modules", views.ModuleViewSet, basename="course-modules")

urlpatterns = [
    path("", include(router.urls)),
    path("", include(courses_router.urls)),
    path("enrollments/", views.EnrollmentListView.as_view(), name="enrollment-list"),
]
'''

# ── storage/urls.py ────────────────────────────────────────────────────────
files["apps/storage/urls.py"] = '''
from django.urls import path
from . import views
urlpatterns = [
    path("upload/session/", views.UploadSessionCreateView.as_view()),
    path("upload/<str:session_token>/chunk/", views.ChunkUploadView.as_view()),
    path("upload/<str:session_token>/status/", views.UploadSessionStatusView.as_view()),
    path("content/<str:cid>/", views.ContentDownloadView.as_view()),
]
'''

# ── crypto/urls.py ─────────────────────────────────────────────────────────
files["apps/crypto/urls.py"] = '''
from django.urls import path
from . import views
urlpatterns = [
    path("keys/generate/", views.GenerateKeyPairView.as_view()),
    path("keys/public/", views.GetPublicKeyView.as_view()),
]
'''

# ── crypto/views.py ────────────────────────────────────────────────────────
files["apps/crypto/views.py"] = '''
import base64, os
from rest_framework.views import APIView
from rest_framework.response import Response
from rest_framework.permissions import IsAuthenticated
from rest_framework import status
from .kyber import generate_hybrid_keypair, HybridPublicKey
from .utils import get_master_key, derive_subkey
from apps.accounts.models import UserKeyPair

class GenerateKeyPairView(APIView):
    permission_classes = [IsAuthenticated]
    def post(self, request):
        from cryptography.hazmat.primitives.ciphers.aead import AESGCM
        kp = generate_hybrid_keypair()
        pub_bytes = kp.get_public_key().serialize()
        master = get_master_key()
        priv_bytes = kp.serialize_private()
        enc_key = derive_subkey(master, f"user-privkey:{request.user.id}")
        nonce = os.urandom(12)
        ct = nonce + AESGCM(enc_key).encrypt(nonce, priv_bytes, str(request.user.id).encode())
        import hashlib
        fp = hashlib.sha256(pub_bytes).hexdigest()
        ukp, created = UserKeyPair.objects.update_or_create(
            user=request.user,
            defaults={"public_key": base64.b64encode(pub_bytes).decode(),
                      "encrypted_private_key": base64.b64encode(ct).decode(),
                      "key_fingerprint": fp})
        return Response({"public_key": base64.b64encode(pub_bytes).decode(),"created": created},
                        status=201 if created else 200)

class GetPublicKeyView(APIView):
    permission_classes = [IsAuthenticated]
    def get(self, request):
        uid = request.query_params.get("user_id", request.user.id)
        try:
            ukp = UserKeyPair.objects.get(user_id=uid)
            return Response({"public_key": ukp.public_key, "user_id": str(uid)})
        except UserKeyPair.DoesNotExist:
            return Response({"error": "No key found"}, status=404)
'''

# ── realtime/routing.py ────────────────────────────────────────────────────
files["apps/realtime/routing.py"] = '''
from django.urls import re_path
from . import consumers
websocket_urlpatterns = [
    re_path(r"ws/live/(?P<session_id>[0-9a-f-]+)/$", consumers.LiveSessionConsumer.as_asgi()),
    re_path(r"ws/quiz/(?P<quiz_id>[0-9a-f-]+)/$", consumers.QuizSessionConsumer.as_asgi()),
    re_path(r"ws/notifications/$", consumers.NotificationConsumer.as_asgi()),
]
'''

# ── realtime/middleware.py ─────────────────────────────────────────────────
files["apps/realtime/middleware.py"] = '''
import logging
from urllib.parse import parse_qs
from channels.db import database_sync_to_async
from channels.middleware import BaseMiddleware
from django.contrib.auth.models import AnonymousUser
from rest_framework_simplejwt.exceptions import InvalidToken, TokenError
from rest_framework_simplejwt.tokens import AccessToken
logger = logging.getLogger(__name__)

@database_sync_to_async
def get_user_from_token(token_str):
    try:
        token = AccessToken(token_str)
        uid = token.get("user_id")
        if not uid: return AnonymousUser()
        from apps.accounts.models import User
        return User.objects.get(id=uid, is_active=True, is_deleted=False)
    except Exception:
        return AnonymousUser()

class JWTAuthMiddleware(BaseMiddleware):
    async def __call__(self, scope, receive, send):
        if scope["type"] == "websocket":
            token = self._extract_token(scope)
            scope["user"] = await get_user_from_token(token) if token else AnonymousUser()
        return await super().__call__(scope, receive, send)
    def _extract_token(self, scope):
        qs = scope.get("query_string", b"").decode()
        params = parse_qs(qs)
        if "token" in params: return params["token"][0]
        headers = dict(scope.get("headers", []))
        protos = headers.get(b"sec-websocket-protocol", b"").decode()
        for p in protos.split(","):
            p = p.strip()
            if p.startswith("jwt."): return p[4:]
        return ""

def JWTAuthMiddlewareStack(inner):
    return JWTAuthMiddleware(inner)
'''

# ── realtime/serializers.py ────────────────────────────────────────────────
files["apps/realtime/serializers.py"] = '''
from rest_framework import serializers
from .models import LiveSession, ChatMessage, QuizSession, Notification

class LiveSessionSerializer(serializers.ModelSerializer):
    class Meta:
        model = LiveSession
        fields = ["id","course","instructor","title_encrypted","scheduled_at","status","created_at"]
        read_only_fields = ["id","instructor","created_at"]

class NotificationSerializer(serializers.ModelSerializer):
    class Meta:
        model = Notification
        fields = ["id","notification_type","encrypted_content","is_read","action_url","created_at"]
        read_only_fields = ["id","created_at"]
'''

# ── realtime/admin.py ─────────────────────────────────────────────────────
files["apps/realtime/admin.py"] = '''
from django.contrib import admin
from .models import LiveSession, QuizSession, Notification

@admin.register(LiveSession)
class LiveSessionAdmin(admin.ModelAdmin):
    list_display = ("id","course","status","scheduled_at")
    readonly_fields = ("id","created_at")

@admin.register(Notification)
class NotificationAdmin(admin.ModelAdmin):
    list_display = ("recipient","notification_type","is_read","created_at")
    readonly_fields = ("id","created_at")
'''

# ── storage/admin.py ──────────────────────────────────────────────────────
files["apps/storage/admin.py"] = '''
from django.contrib import admin
from .models import IPFSContent, UploadSession

@admin.register(IPFSContent)
class IPFSContentAdmin(admin.ModelAdmin):
    list_display = ("cid","uploader","content_type","size_bytes","is_pinned","created_at")
    readonly_fields = ("id","cid","created_at")

@admin.register(UploadSession)
class UploadSessionAdmin(admin.ModelAdmin):
    list_display = ("uploader","status","received_chunks","expected_chunks","expires_at")
    readonly_fields = ("id","session_token","created_at")
'''

# ── storage/tasks.py ──────────────────────────────────────────────────────
files["apps/storage/tasks.py"] = '''
import logging
from celery import shared_task
logger = logging.getLogger(__name__)

@shared_task
def verify_ipfs_pins():
    from apps.storage.models import IPFSContent
    from apps.storage.ipfs import IPFSClient
    from django.utils import timezone
    client = IPFSClient()
    if not client.is_available():
        return {"verified": 0, "unpinned": 0}
    count = 0
    for c in IPFSContent.objects.filter(is_pinned=True).exclude(cid__startswith="local:"):
        if client.get_stats(c.cid):
            c.pin_verified_at = timezone.now()
            c.save(update_fields=["pin_verified_at"])
            count += 1
    return {"verified": count}

@shared_task
def cleanup_expired_upload_sessions():
    from apps.storage.models import UploadSession
    from django.utils import timezone
    deleted, _ = UploadSession.objects.filter(
        expires_at__lt=timezone.now(), status__in=["pending","failed"]).delete()
    return deleted
'''

# ── frontend/src/App.jsx ───────────────────────────────────────────────────
files["frontend/src/App.jsx"] = '''
import { useState } from "react";
import CryptoUploader from "./components/CryptoUploader.jsx";
import MFASetup from "./components/MFASetup.jsx";

export default function App() {
  const [view, setView] = useState("home");
  const nav = ["home","upload","mfa"];
  return (
    <div style={{minHeight:"100vh",background:"#020617",color:"#e2e8f0",fontFamily:"system-ui"}}>
      <nav style={{display:"flex",gap:12,padding:"14px 24px",background:"#0f172a",borderBottom:"1px solid #1e293b",alignItems:"center"}}>
        <span style={{fontWeight:800,color:"#a5b4fc",marginRight:12}}>🔒 BlackLearn</span>
        {nav.map(v=>(
          <button key={v} onClick={()=>setView(v)} style={{background:view===v?"rgba(99,102,241,.2)":"transparent",border:"1px solid",borderColor:view===v?"#6366f1":"#334155",color:view===v?"#a5b4fc":"#94a3b8",borderRadius:6,padding:"5px 14px",cursor:"pointer",fontSize:"0.85rem",fontWeight:600,textTransform:"capitalize"}}>
            {v==="home"?"🏠 Home":v==="upload"?"📤 Upload":"🔐 MFA"}
          </button>
        ))}
      </nav>
      <main style={{padding:"32px 24px",maxWidth:860,margin:"0 auto"}}>
        {view==="home" && <Home/>}
        {view==="upload" && <CryptoUploader courseId="demo" lessonId="demo" onUploadComplete={r=>console.log(r)}/>}
        {view==="mfa" && <MFASetup onComplete={()=>alert("MFA enabled!")}/>}
      </main>
    </div>
  );
}

function Home(){
  return (
    <div style={{textAlign:"center",paddingTop:40}}>
      <h1 style={{fontSize:"2rem",background:"linear-gradient(135deg,#6366f1,#a5b4fc)",WebkitBackgroundClip:"text",WebkitTextFillColor:"transparent"}}>BlackLearn</h1>
      <p style={{color:"#64748b"}}>Privacy-first, post-quantum encrypted LMS. Server hanya menyimpan ciphertext.</p>
    </div>
  );
}
'''

# ── frontend/src/main.jsx ─────────────────────────────────────────────────
files["frontend/src/main.jsx"] = '''
import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import App from "./App.jsx";
const root = document.getElementById("root");
if(root) createRoot(root).render(<StrictMode><App/></StrictMode>);
'''

# ── frontend/index.html ───────────────────────────────────────────────────
files["frontend/index.html"] = '''<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8"/>
  <meta name="viewport" content="width=device-width,initial-scale=1.0"/>
  <title>BlackLearn</title>
  <style>*{box-sizing:border-box;margin:0;padding:0}body{background:#020617;color:#e2e8f0}</style>
</head>
<body>
  <div id="root"></div>
  <script type="module" src="/src/main.jsx"></script>
</body>
</html>
'''

# ── frontend/vite.config.js ───────────────────────────────────────────────
files["frontend/vite.config.js"] = '''
import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";
export default defineConfig({
  plugins: [react()],
  build: { outDir: "dist" },
  server: {
    proxy: {
      "/api": { target: "http://localhost:8000", changeOrigin: true },
      "/ws":  { target: "ws://localhost:8000",  ws: true, changeOrigin: true },
    }
  }
});
'''

# ── frontend/package.json ─────────────────────────────────────────────────
files["frontend/package.json"] = '''{
  "name": "blacklearn-frontend",
  "version": "1.0.0",
  "private": true,
  "type": "module",
  "scripts": {
    "dev": "vite",
    "build": "vite build",
    "preview": "vite preview"
  },
  "dependencies": {
    "react": "^18.3.1",
    "react-dom": "^18.3.1"
  },
  "devDependencies": {
    "@vitejs/plugin-react": "^4.3.1",
    "vite": "^5.3.4"
  }
}
'''

# ── pytest.ini ────────────────────────────────────────────────────────────
files["pytest.ini"] = '''[pytest]
DJANGO_SETTINGS_MODULE = config.settings.development
python_files = tests.py test_*.py
addopts = -v --tb=short
'''

# Tulis semua file
written = 0
skipped = 0
for path, content in files.items():
    full = os.path.join(BASE, path)
    os.makedirs(os.path.dirname(full), exist_ok=True)
    if not os.path.exists(full):
        with open(full, "w") as f:
            f.write(content.lstrip("\n"))
        written += 1
    else:
        skipped += 1

print(f"  Ditulis: {written} file baru")
print(f"  Skip:    {skipped} file sudah ada")
PYEOF

echo ""
echo "========================================"
echo "  Setup selesai!"
echo "========================================"
echo ""
echo "Jalankan sekarang:"
echo "  bash install.sh"
