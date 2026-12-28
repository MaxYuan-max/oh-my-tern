import fcntl
import os
from pathlib import Path
import queue
import socket
import sys
import tempfile
import threading
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from prepare_udp import _log_has_ready, authenticated, keep_running
from udp_relay import relay


class DirectAuthenticationTests(unittest.TestCase):
    ADDRESS = '192.0.2.9:7709'
    IDENTITY = 'user@target'
    SUCCESS = ('ok   udp          192.0.2.9:7709 answers over UDP 7709 (QUIC)\n'
               'ok   host key     SHA256:example is the one pinned in /test/known_hosts\n'
               'ok   auth         accepted: SHA256:user via ssh key from 192.0.2.9 as user@target\n')

    SUCCESS_ZH = ('正常   udp          192.0.2.9:7709 的 UDP 7709 端口有响应（QUIC）\n'
                  '正常   host key     SHA256:example 与 /test/known_hosts 中固定的密钥一致\n'
                  '正常   auth         已接受：SHA256:user via ssh key from 192.0.2.9 as user@target\n')

    def test_requires_the_direct_route_and_expected_authenticated_identity(self):
        self.assertTrue(authenticated(self.SUCCESS, self.ADDRESS, self.IDENTITY))
        for wrong in (self.SUCCESS.replace('from 192.0.2.9', 'from relay'),
                      self.SUCCESS.replace('as user@target', 'as user@other'),
                      self.SUCCESS.replace('is the one pinned', 'was not pinned'),
                      self.SUCCESS.replace('7709 answers', '8376 answers')):
            self.assertFalse(authenticated(wrong, self.ADDRESS, self.IDENTITY))

    def test_accepts_localized_zh_doctor_output(self):
        self.assertTrue(authenticated(self.SUCCESS_ZH, self.ADDRESS, self.IDENTITY))
        for wrong in (self.SUCCESS_ZH.replace('from 192.0.2.9', 'from 10.0.0.1'),
                      self.SUCCESS_ZH.replace('as user@target', 'as user@other'),
                      self.SUCCESS_ZH.replace('中固定的密钥一致', '未固定'),
                      self.SUCCESS_ZH.replace('192.0.2.9:7709 的', '192.0.2.9:8376 的')):
            self.assertFalse(authenticated(wrong, self.ADDRESS, self.IDENTITY))


class RelayingTests(unittest.TestCase):
    def run_relay(self, allowed):
        backend = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.addCleanup(backend.close)
        backend.bind(('127.0.0.1', 0))
        backend.settimeout(1.2)
        lease, client = os.pipe()
        messages = queue.Queue()
        worker = threading.Thread(target=relay, args=(('127.0.0.1', 0), backend.getsockname(),
                                                       allowed, lease, messages.put), daemon=True)
        worker.start()

        def stop():
            os.close(client)
            worker.join(2)
            os.close(lease)
            self.assertFalse(worker.is_alive(), 'relay must stop when the control lease closes')

        self.addCleanup(stop)
        address = messages.get(timeout=2).split()[3]
        return backend, ('127.0.0.1', int(address.rsplit(':', 1)[1]))

    def test_each_client_has_its_own_reply_path(self):
        back, uri = self.run_relay('127.0.0.1')
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as a, socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as b:
            a.settimeout(1)
            b.settimeout(1)
            a.sendto(b'a', uri)
            b.sendto(b'b', uri)
            clients = dict(back.recvfrom(10) for _ in range(2))
            self.assertNotEqual(clients[b'a'], clients[b'b'])
            back.sendto(b'B', clients[b'b'])
            back.sendto(b'A', clients[b'a'])
            self.assertEqual(a.recvfrom(10), (b'A', uri))
            self.assertEqual(b.recvfrom(10), (b'B', uri))

    def test_refuses_an_ip_other_than_the_ssh_client(self):
        back, uri = self.run_relay('192.0.2.9')
        back.settimeout(.2)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as source:
            source.sendto(b'must not forward', uri)
            with self.assertRaises(socket.timeout):
                back.recvfrom(128)


class WorkerLifecycleTests(unittest.TestCase):
    ROUTE = {'ssh': 'jump.example', 'host': 'jump', 'address': 'u@192.0.2.9:7709', 'identity': 'u@t'}
    ARGS = ['jump', '192.0.2.9', '7709', '10.0.0.1', '8376']

    def test_retries_after_timeout_and_stops_on_clean_idle_exit(self):
        outcomes = iter([(255, 1.0), (255, 1.0), (0, 600.0)])
        calls = []
        sleeps = []

        def fake_session(route, command, should_stop, should_restart):
            calls.append(route['ssh'])
            return next(outcomes)

        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp)
            rc = keep_running('host-test', self.ROUTE, self.ARGS, state=state,
                              run_session=fake_session, sleep_fn=sleeps.append)
            self.assertEqual(rc, 0)
            self.assertEqual(len(calls), 3)
            self.assertTrue(sleeps)
            self.assertFalse((state / 'host-test-udp.pid').exists())

    def test_single_instance_lock_skips_duplicate_worker(self):
        called = []
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp)
            with (state / 'host-dup-udp-worker.lock').open('a') as held:
                fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
                rc = keep_running('host-dup', self.ROUTE, self.ARGS, state=state,
                                  run_session=lambda *_: (called.append(1) or (0, 600.0)))
            self.assertEqual(rc, 0)
            self.assertEqual(called, [])

    def test_log_has_ready_checks_only_new_bytes(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / 'host-udp.log'
            log.write_text('UDP ready on 192.0.2.9:7709 for 10.0.0.2\n')
            pos = log.stat().st_size
            self.assertFalse(_log_has_ready(log, pos))
            with log.open('a') as stream:
                stream.write('UDP ready on 192.0.2.9:7709 for 10.0.0.3\n')
            self.assertTrue(_log_has_ready(log, pos))
