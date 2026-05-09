"""
Django Channels WebSocket consumers.
All consumers authenticate via JWT on connect.
Chat messages and quiz answers are encrypted end-to-end.
"""
import json
import logging
from datetime import datetime

from channels.db import database_sync_to_async
from channels.generic.websocket import AsyncWebsocketConsumer

logger = logging.getLogger(__name__)


class BaseAuthenticatedConsumer(AsyncWebsocketConsumer):
    """Base consumer that enforces JWT authentication on connect."""

    async def connect(self):
        user = self.scope.get('user')
        if not user or not user.is_authenticated:
            logger.warning("WebSocket connect rejected: unauthenticated")
            await self.close(code=4001)
            return

        self.user = user
        await self.on_authenticated_connect()

    async def on_authenticated_connect(self):
        """Override in subclasses."""
        await self.accept()

    async def disconnect(self, close_code):
        await self.on_disconnect(close_code)

    async def on_disconnect(self, close_code):
        pass

    async def _send_json(self, data: dict):
        await self.send(text_data=json.dumps(data))

    async def _send_error(self, message: str, code: int = 400):
        await self._send_json({'type': 'error', 'message': message, 'code': code})


class LiveSessionConsumer(BaseAuthenticatedConsumer):
    """
    Real-time live lecture/class room consumer.
    Handles: join/leave events, instructor signals, participant list, chat.
    """

    async def on_authenticated_connect(self):
        self.session_id = self.scope['url_route']['kwargs']['session_id']
        self.room_group = f'live_{self.session_id}'

        # Verify user has access to this live session
        if not await self._can_access_session():
            await self.close(code=4003)
            return

        await self.channel_layer.group_add(self.room_group, self.channel_name)
        await self.accept()

        # Announce join
        await self.channel_layer.group_send(
            self.room_group,
            {
                'type': 'participant_join',
                'user_id': str(self.user.id),
                'display_name': self.user.display_name or self.user.email,
                'timestamp': datetime.utcnow().isoformat(),
            }
        )

        # Send current session state to the new participant
        session_state = await self._get_session_state()
        await self._send_json({'type': 'session_state', **session_state})
        logger.info(f"User {self.user.id} joined live session {self.session_id}")

    async def on_disconnect(self, close_code):
        if hasattr(self, 'room_group'):
            await self.channel_layer.group_send(
                self.room_group,
                {
                    'type': 'participant_leave',
                    'user_id': str(self.user.id),
                    'timestamp': datetime.utcnow().isoformat(),
                }
            )
            await self.channel_layer.group_discard(self.room_group, self.channel_name)

    async def receive(self, text_data):
        try:
            data = json.loads(text_data)
        except json.JSONDecodeError:
            await self._send_error('Invalid JSON')
            return

        msg_type = data.get('type')
        handlers = {
            'chat_message': self.handle_chat_message,
            'raise_hand': self.handle_raise_hand,
            'instructor_signal': self.handle_instructor_signal,
            'ping': self.handle_ping,
        }

        handler = handlers.get(msg_type)
        if handler:
            await handler(data)
        else:
            await self._send_error(f'Unknown message type: {msg_type}')

    async def handle_chat_message(self, data):
        """
        Chat messages are encrypted client-side (E2EE).
        Server relays the encrypted blob without seeing plaintext.
        """
        encrypted_content = data.get('encrypted_content', '')
        if not encrypted_content:
            await self._send_error('No content')
            return

        # Save encrypted message to DB
        msg_id = await self._save_chat_message(encrypted_content)

        await self.channel_layer.group_send(
            self.room_group,
            {
                'type': 'chat_message',
                'message_id': msg_id,
                'sender_id': str(self.user.id),
                'sender_name': self.user.display_name or self.user.email,
                'encrypted_content': encrypted_content,
                'timestamp': datetime.utcnow().isoformat(),
            }
        )

    async def handle_raise_hand(self, data):
        await self.channel_layer.group_send(
            self.room_group,
            {
                'type': 'hand_raised',
                'user_id': str(self.user.id),
                'display_name': self.user.display_name or self.user.email,
                'raised': data.get('raised', True),
            }
        )

    async def handle_instructor_signal(self, data):
        """Only instructors can send instructor signals."""
        if not await self._is_instructor():
            await self._send_error('Unauthorized', 403)
            return

        signal_type = data.get('signal')
        if signal_type not in ('mute_all', 'start_quiz', 'end_session', 'share_screen'):
            await self._send_error('Invalid signal')
            return

        await self.channel_layer.group_send(
            self.room_group,
            {
                'type': 'instructor_signal',
                'signal': signal_type,
                'instructor_id': str(self.user.id),
                'payload': data.get('payload', {}),
                'timestamp': datetime.utcnow().isoformat(),
            }
        )

    async def handle_ping(self, data):
        await self._send_json({'type': 'pong', 'timestamp': datetime.utcnow().isoformat()})

    # Channel layer event handlers (broadcast → client)
    async def participant_join(self, event):
        await self._send_json(event)

    async def participant_leave(self, event):
        await self._send_json(event)

    async def chat_message(self, event):
        await self._send_json(event)

    async def hand_raised(self, event):
        await self._send_json(event)

    async def instructor_signal(self, event):
        await self._send_json(event)

    async def quiz_started(self, event):
        await self._send_json(event)

    # DB helpers
    @database_sync_to_async
    def _can_access_session(self) -> bool:
        from apps.realtime.models import LiveSession
        from apps.courses.models import Enrollment
        try:
            session = LiveSession.objects.select_related('course').get(
                id=self.session_id
            )
            user = self.user
            from apps.accounts.models import UserRole
            if user.role in (UserRole.ADMIN, UserRole.SUPER_ADMIN):
                return True
            if session.course.instructor_id == user.id:
                return True
            return Enrollment.objects.filter(
                student=user, course=session.course, is_active=True
            ).exists()
        except Exception:
            return False

    @database_sync_to_async
    def _is_instructor(self) -> bool:
        from apps.realtime.models import LiveSession
        try:
            session = LiveSession.objects.get(id=self.session_id)
            return session.course.instructor_id == self.user.id
        except Exception:
            return self.user.is_instructor

    @database_sync_to_async
    def _get_session_state(self) -> dict:
        from apps.realtime.models import LiveSession
        try:
            session = LiveSession.objects.get(id=self.session_id)
            return {
                'session_id': str(session.id),
                'started_at': session.started_at.isoformat() if session.started_at else None,
                'is_recording': session.is_recording,
            }
        except Exception:
            return {}

    @database_sync_to_async
    def _save_chat_message(self, encrypted_content: str) -> str:
        from apps.realtime.models import ChatMessage, LiveSession
        try:
            session = LiveSession.objects.get(id=self.session_id)
            msg = ChatMessage.objects.create(
                session=session,
                sender=self.user,
                encrypted_content=encrypted_content,
            )
            return str(msg.id)
        except Exception as e:
            logger.error(f"Failed to save chat message: {e}")
            return ''


class QuizSessionConsumer(BaseAuthenticatedConsumer):
    """
    Real-time quiz consumer.
    Quiz questions are broadcast encrypted; answers submitted encrypted.
    """

    async def on_authenticated_connect(self):
        self.quiz_id = self.scope['url_route']['kwargs']['quiz_id']
        self.room_group = f'quiz_{self.quiz_id}'

        if not await self._can_access_quiz():
            await self.close(code=4003)
            return

        await self.channel_layer.group_add(self.room_group, self.channel_name)
        await self.accept()

        quiz_state = await self._get_quiz_state()
        await self._send_json({'type': 'quiz_state', **quiz_state})

    async def on_disconnect(self, close_code):
        if hasattr(self, 'room_group'):
            await self.channel_layer.group_discard(self.room_group, self.channel_name)

    async def receive(self, text_data):
        try:
            data = json.loads(text_data)
        except json.JSONDecodeError:
            await self._send_error('Invalid JSON')
            return

        msg_type = data.get('type')

        if msg_type == 'submit_answer':
            await self.handle_submit_answer(data)
        elif msg_type == 'next_question' and await self._is_instructor():
            await self.handle_next_question(data)
        elif msg_type == 'end_quiz' and await self._is_instructor():
            await self.handle_end_quiz(data)
        else:
            await self._send_error(f'Unknown or unauthorized: {msg_type}')

    async def handle_submit_answer(self, data):
        """
        Student submits an encrypted answer.
        Server stores encrypted blob; decryption only at reveal time.
        """
        encrypted_answer = data.get('encrypted_answer', '')
        question_index = data.get('question_index', 0)

        if not encrypted_answer:
            await self._send_error('No answer provided')
            return

        # Idempotent save — one answer per question per student
        saved = await self._save_answer(question_index, encrypted_answer)

        # Acknowledge to student only (not broadcast)
        await self._send_json({
            'type': 'answer_acknowledged',
            'question_index': question_index,
            'saved': saved,
        })

        # Notify instructor of new answer count (no content revealed)
        await self.channel_layer.group_send(
            self.room_group,
            {
                'type': 'answer_received',
                'question_index': question_index,
                'respondent_count': await self._get_answer_count(question_index),
            }
        )

    async def handle_next_question(self, data):
        await self.channel_layer.group_send(
            self.room_group,
            {
                'type': 'question_broadcast',
                'question_index': data.get('question_index', 0),
                'encrypted_question': data.get('encrypted_question', ''),
                'time_limit_seconds': data.get('time_limit_seconds', 60),
                'timestamp': datetime.utcnow().isoformat(),
            }
        )

    async def handle_end_quiz(self, data):
        await database_sync_to_async(self._mark_quiz_ended)()
        await self.channel_layer.group_send(
            self.room_group,
            {
                'type': 'quiz_ended',
                'timestamp': datetime.utcnow().isoformat(),
            }
        )

    # Channel layer event handlers
    async def answer_received(self, event):
        if await self._is_instructor():
            await self._send_json(event)

    async def question_broadcast(self, event):
        await self._send_json(event)

    async def quiz_ended(self, event):
        await self._send_json(event)

    @database_sync_to_async
    def _can_access_quiz(self) -> bool:
        from apps.realtime.models import QuizSession
        from apps.courses.models import Enrollment
        try:
            quiz = QuizSession.objects.select_related('course').get(id=self.quiz_id)
            user = self.user
            from apps.accounts.models import UserRole
            if user.role in (UserRole.ADMIN, UserRole.SUPER_ADMIN):
                return True
            if quiz.course.instructor_id == user.id:
                return True
            return Enrollment.objects.filter(
                student=user, course=quiz.course, is_active=True
            ).exists()
        except Exception:
            return False

    @database_sync_to_async
    def _is_instructor(self) -> bool:
        from apps.realtime.models import QuizSession
        try:
            quiz = QuizSession.objects.get(id=self.quiz_id)
            return quiz.course.instructor_id == self.user.id
        except Exception:
            return False

    @database_sync_to_async
    def _get_quiz_state(self) -> dict:
        from apps.realtime.models import QuizSession
        try:
            quiz = QuizSession.objects.get(id=self.quiz_id)
            return {
                'quiz_id': str(quiz.id),
                'status': quiz.status,
                'current_question_index': quiz.current_question_index,
            }
        except Exception:
            return {}

    @database_sync_to_async
    def _save_answer(self, question_index: int, encrypted_answer: str) -> bool:
        from apps.realtime.models import QuizAnswer, QuizSession
        try:
            quiz = QuizSession.objects.get(id=self.quiz_id)
            QuizAnswer.objects.update_or_create(
                quiz=quiz,
                student=self.user,
                question_index=question_index,
                defaults={'encrypted_answer': encrypted_answer},
            )
            return True
        except Exception as e:
            logger.error(f"Failed to save quiz answer: {e}")
            return False

    @database_sync_to_async
    def _get_answer_count(self, question_index: int) -> int:
        from apps.realtime.models import QuizAnswer, QuizSession
        try:
            quiz = QuizSession.objects.get(id=self.quiz_id)
            return QuizAnswer.objects.filter(
                quiz=quiz, question_index=question_index
            ).count()
        except Exception:
            return 0

    def _mark_quiz_ended(self):
        from apps.realtime.models import QuizSession
        QuizSession.objects.filter(id=self.quiz_id).update(status='ended')


class NotificationConsumer(BaseAuthenticatedConsumer):
    """
    Per-user notification channel.
    Each user has their own private channel.
    """

    async def on_authenticated_connect(self):
        self.user_group = f'notifications_{self.user.id}'
        await self.channel_layer.group_add(self.user_group, self.channel_name)
        await self.accept()

        # Send any unread notifications
        unread = await self._get_unread_notifications()
        if unread:
            await self._send_json({'type': 'unread_notifications', 'notifications': unread})

    async def on_disconnect(self, close_code):
        if hasattr(self, 'user_group'):
            await self.channel_layer.group_discard(self.user_group, self.channel_name)

    async def receive(self, text_data):
        try:
            data = json.loads(text_data)
        except json.JSONDecodeError:
            return

        if data.get('type') == 'mark_read':
            await self._mark_notification_read(data.get('notification_id'))

    async def notification(self, event):
        """Receive notification from channel layer and send to client."""
        await self._send_json(event)

    @database_sync_to_async
    def _get_unread_notifications(self) -> list:
        from apps.realtime.models import Notification
        return list(
            Notification.objects.filter(
                recipient=self.user, is_read=False
            ).values('id', 'notification_type', 'encrypted_content', 'created_at')[:20]
        )

    @database_sync_to_async
    def _mark_notification_read(self, notification_id: str):
        from apps.realtime.models import Notification
        if notification_id:
            Notification.objects.filter(
                id=notification_id, recipient=self.user
            ).update(is_read=True)
