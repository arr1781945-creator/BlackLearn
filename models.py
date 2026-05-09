import uuid
import base64
from django.db import models
from django.contrib.auth.models import AbstractBaseUser, PermissionsMixin, BaseUserManager
from django.utils import timezone
from django.utils.translation import gettext_lazy as _


class SoftDeleteQuerySet(models.QuerySet):
    def delete(self):
        return self.update(is_deleted=True, deleted_at=timezone.now())

    def hard_delete(self):
        return super().delete()

    def alive(self):
        return self.filter(is_deleted=False)


class SoftDeleteManager(models.Manager):
    def get_queryset(self):
        return SoftDeleteQuerySet(self.model, using=self._db).filter(is_deleted=False)


class TimestampedModel(models.Model):
    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    created_at = models.DateTimeField(auto_now_add=True, db_index=True)
    updated_at = models.DateTimeField(auto_now=True)
    is_deleted = models.BooleanField(default=False, db_index=True)
    deleted_at = models.DateTimeField(null=True, blank=True)

    objects = SoftDeleteManager()
    all_objects = models.Manager()

    class Meta:
        abstract = True

    def delete(self, using=None, keep_parents=False):
        self.is_deleted = True
        self.deleted_at = timezone.now()
        self.save(update_fields=['is_deleted', 'deleted_at'])

    def hard_delete(self):
        super().delete()


class UserRole(models.TextChoices):
    SUPER_ADMIN = 'super_admin', _('Super Admin')
    ADMIN = 'admin', _('Admin')
    INSTRUCTOR = 'instructor', _('Instructor')
    STUDENT = 'student', _('Student')
    GUEST = 'guest', _('Guest')


class UserManager(BaseUserManager):
    def create_user(self, email, password=None, **extra_fields):
        if not email:
            raise ValueError('Email is required')
        email = self.normalize_email(email)
        extra_fields.setdefault('role', UserRole.STUDENT)
        user = self.model(email=email, **extra_fields)
        if password:
            user.set_password(password)
        user.save(using=self._db)
        return user

    def create_superuser(self, email, password=None, **extra_fields):
        extra_fields['role'] = UserRole.SUPER_ADMIN
        extra_fields['is_staff'] = True
        extra_fields['is_superuser'] = True
        extra_fields['mfa_enabled'] = True
        return self.create_user(email, password, **extra_fields)


class User(AbstractBaseUser, PermissionsMixin):
    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    email = models.EmailField(unique=True, db_index=True)
    display_name = models.CharField(max_length=150, blank=True)
    role = models.CharField(max_length=20, choices=UserRole.choices, default=UserRole.STUDENT, db_index=True)

    is_active = models.BooleanField(default=True)
    is_staff = models.BooleanField(default=False)
    mfa_enabled = models.BooleanField(default=False)
    email_verified = models.BooleanField(default=False)

    # ZK: No plaintext PII — store only encrypted blobs
    # Real name, phone etc. go in UserProfile encrypted fields
    zk_identity_commitment = models.CharField(max_length=64, blank=True, db_index=True)

    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)
    is_deleted = models.BooleanField(default=False)
    deleted_at = models.DateTimeField(null=True, blank=True)
    last_login_ip = models.GenericIPAddressField(null=True, blank=True)
    last_login_user_agent_hash = models.CharField(max_length=64, blank=True)

    objects = UserManager()

    USERNAME_FIELD = 'email'
    REQUIRED_FIELDS = []

    class Meta:
        db_table = 'accounts_user'
        indexes = [
            models.Index(fields=['email', 'is_deleted']),
            models.Index(fields=['role', 'is_active']),
        ]

    def __str__(self):
        return self.email

    def get_full_name(self):
        return self.display_name or self.email

    @property
    def is_instructor(self):
        return self.role in (UserRole.INSTRUCTOR, UserRole.ADMIN, UserRole.SUPER_ADMIN)

    @property
    def is_admin(self):
        return self.role in (UserRole.ADMIN, UserRole.SUPER_ADMIN)


class UserProfile(TimestampedModel):
    """Extended user profile — all sensitive fields are encrypted."""
    user = models.OneToOneField(User, on_delete=models.CASCADE, related_name='profile')

    # All PII stored encrypted; encrypt/decrypt via apps.crypto.utils
    encrypted_full_name = models.TextField(blank=True)
    encrypted_phone = models.TextField(blank=True)
    encrypted_bio = models.TextField(blank=True)
    encrypted_location = models.TextField(blank=True)

    avatar_cid = models.CharField(max_length=64, blank=True)  # IPFS CID
    timezone = models.CharField(max_length=50, default='UTC')
    language = models.CharField(max_length=10, default='en')
    notification_preferences = models.JSONField(default=dict)

    class Meta:
        db_table = 'accounts_userprofile'


class MFADeviceType(models.TextChoices):
    TOTP = 'totp', _('TOTP (Authenticator App)')
    FIDO2 = 'fido2', _('FIDO2 / WebAuthn')
    DILITHIUM_TOKEN = 'dilithium', _('Dilithium3 Hardware Token')
    BACKUP_CODES = 'backup', _('Backup Codes')


class MFADevice(TimestampedModel):
    user = models.ForeignKey(User, on_delete=models.CASCADE, related_name='mfa_devices')
    device_type = models.CharField(max_length=20, choices=MFADeviceType.choices)
    name = models.CharField(max_length=100)
    is_active = models.BooleanField(default=True)
    is_confirmed = models.BooleanField(default=False)
    last_used = models.DateTimeField(null=True, blank=True)

    # TOTP fields
    totp_secret = models.CharField(max_length=64, blank=True)  # base32 encoded

    # FIDO2 fields
    fido2_credential_id = models.BinaryField(blank=True, null=True)
    fido2_credential_public_key = models.BinaryField(blank=True, null=True)
    fido2_sign_count = models.BigIntegerField(default=0)
    fido2_aaguid = models.UUIDField(null=True, blank=True)
    fido2_rp_id = models.CharField(max_length=253, blank=True)

    # Dilithium3 hardware token fields (stub)
    dilithium_public_key = models.TextField(blank=True)  # base64 encoded
    dilithium_token_serial = models.CharField(max_length=64, blank=True)

    # Backup codes (hashed)
    backup_codes_hash = models.JSONField(default=list)

    class Meta:
        db_table = 'accounts_mfadevice'
        indexes = [
            models.Index(fields=['user', 'device_type', 'is_active']),
        ]


class OAuthConnection(TimestampedModel):
    user = models.ForeignKey(User, on_delete=models.CASCADE, related_name='oauth_connections')
    provider = models.CharField(max_length=50)  # 'google', 'github', 'microsoft'
    provider_user_id = models.CharField(max_length=255)
    access_token_encrypted = models.TextField(blank=True)
    refresh_token_encrypted = models.TextField(blank=True)
    token_expires_at = models.DateTimeField(null=True, blank=True)
    scopes = models.JSONField(default=list)

    class Meta:
        db_table = 'accounts_oauthconnection'
        unique_together = ('provider', 'provider_user_id')


class AuditLog(models.Model):
    """Immutable audit log — no soft delete, no update."""
    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.ForeignKey(User, on_delete=models.SET_NULL, null=True, blank=True, related_name='audit_logs')
    action = models.CharField(max_length=100, db_index=True)
    resource_type = models.CharField(max_length=100, blank=True, db_index=True)
    resource_id = models.CharField(max_length=255, blank=True)
    ip_address = models.GenericIPAddressField(null=True, blank=True)
    user_agent_hash = models.CharField(max_length=64, blank=True)
    status = models.CharField(max_length=20, default='success')
    details = models.JSONField(default=dict)
    created_at = models.DateTimeField(auto_now_add=True, db_index=True)

    class Meta:
        db_table = 'accounts_auditlog'
        indexes = [
            models.Index(fields=['user', 'action', 'created_at']),
            models.Index(fields=['resource_type', 'resource_id']),
        ]

    def save(self, *args, **kwargs):
        # Prevent updates to audit logs
        if self.pk and AuditLog.objects.filter(pk=self.pk).exists():
            raise ValueError("Audit logs are immutable")
        super().save(*args, **kwargs)


class UserKeyPair(TimestampedModel):
    """Stores user's Kyber + X25519 hybrid KEM public key."""
    user = models.OneToOneField(User, on_delete=models.CASCADE, related_name='keypair')
    public_key = models.TextField()  # base64-encoded serialized HybridPublicKey
    encrypted_private_key = models.TextField(blank=True)  # encrypted with master key
    key_fingerprint = models.CharField(max_length=64, db_index=True)

    class Meta:
        db_table = 'accounts_userkeypair'

    def save(self, *args, **kwargs):
        if not self.key_fingerprint:
            import hashlib
            import base64
            pub_bytes = base64.b64decode(self.public_key)
            self.key_fingerprint = hashlib.sha256(pub_bytes).hexdigest()
        super().save(*args, **kwargs)


class SessionToken(TimestampedModel):
    """Tracks active sessions for session binding."""
    user = models.ForeignKey(User, on_delete=models.CASCADE, related_name='sessions')
    token_hash = models.CharField(max_length=64, unique=True, db_index=True)
    ip_address = models.GenericIPAddressField()
    user_agent_hash = models.CharField(max_length=64)
    expires_at = models.DateTimeField()
    is_revoked = models.BooleanField(default=False)
    last_used = models.DateTimeField(auto_now=True)

    class Meta:
        db_table = 'accounts_sessiontoken'

    def is_valid(self):
        from django.utils import timezone
        return not self.is_revoked and self.expires_at > timezone.now()
