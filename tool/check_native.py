"""Exercise the actual Java transport with loopback HTTPS and ephemeral keys."""
import base64
import hashlib
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import ssl
import subprocess
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / 'android/app/src/main/java/org/localcast/localst/CastSession.java'
events = []

# A zero status drops the connection before sending any HTTP response.
def reply(path, status=200, body=b'{}'):
    return (path, status, body)


def listing(body=b'[]', status=200):
    return reply('configured_networks', status, body)


def save(status=200):
    return reply('save_wifi', status)


empty = listing()
present = listing(b'[{"ssid":"Lab","wpa_id":0}]')
connect = reply('connect_wifi')
dropped = save(0)
details = 'eureka_info?options=detail&params=device_info'
discovery = 'bluetooth/discovery'
bt_status = 'bluetooth/status'
discovery_off = reply(bt_status, body=b'{"discovery_enabled":false,"scanning_enabled":true}')
discovery_on = reply(bt_status, body=b'{"discovery_enabled":true,"scanning_enabled":false}')
paired = 'bluetooth/get_bonded'
bond = 'bluetooth/bond'
mac = '02:1a:2B:3C:4D:5E'
device_list = reply(paired, body=json.dumps([{'name': 'Phone', 'mac_address': mac}]).encode())
script = [
    reply('eureka_info'), reply('scan_wifi'), reply('scan_results', body=b'[]'),
    empty, connect, save(),                                 # normal
    empty, reply('connect_wifi', 403),                      # denied, no save
    empty, reply('connect_wifi', 0),                        # lost connect, no retry
    empty, connect, dropped, present,                       # first save persisted
    empty, connect, dropped, empty, save(),                 # second save works
    empty, connect, save(503), empty, save(408), empty, save(502), empty, save(),
    empty, connect, *([dropped, empty] * 4),                # retry limit
    empty, connect, save(403),                              # permanent failure
    empty, connect, save(401),                              # auth required
    empty, connect, save(400),                              # bad request
    present, connect, dropped, present, save(),             # old entry
    listing(status=404), connect, dropped, present, save(), # unknown baseline
    empty, connect, *([dropped, empty] * 3), dropped, present,  # last read resolves
    empty, connect, dropped, listing(b'bad JSON'), save(),  # unusable check
    reply('set_eureka_info'), reply('assistant/set_night_mode_params'), reply('assistant/set_night_mode_params'),
    empty, reply('forget_wifi'), reply('reboot'),
    reply('reboot'), reply('reboot', 403), reply('reboot', 0),  # three independent reset cases
    reply(details, body=b'{"device_info":{"model_name":"Google Home Mini"}}'),
    discovery_off, reply(discovery), discovery_on, reply(discovery), discovery_off,
    reply(bt_status, 403), discovery_on,
    reply(discovery, 401), reply(discovery, 403), reply(discovery, 404),
    reply(discovery), reply(discovery),
    device_list, reply(bond), reply(paired, body=b'[]'),
    reply(paired, 401), device_list, reply(bond, 403), reply(bond), reply(paired, body=b'[]'),
    reply('supported_locales', body=b'[{"locale":"it-IT","display_string":"Italiano"}]'),
    reply('supported_timezones', body=b'[{"timezone":"Europe/Rome","display_string":"Rome"}]'),
    reply('supported_locales', 403), reply('supported_timezones', body=b'[]'),
    reply('set_eureka_info'),
    empty, connect, dropped,  # the subsequent TLS certificate change blocks HTTP
]


class Device(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def serve(self):
        data = self.rfile.read(int(self.headers.get('Content-Length', 0)))
        events.append((self.command, self.path, self.connection.version(),
                       self.headers.get('Content-Type'), data,
                       self.headers.get('cast-local-authorization-token')))
        index = len(events) - 1
        if index >= len(script) or self.path != '/setup/' + script[index][0]:
            self.send_error(400)
            return
        _, status, response = script[index]
        if status == 0:
            self.close_connection = True
            return
        self.send_response(status)
        self.send_header('Content-Length', str(len(response)))
        self.end_headers()
        self.wfile.write(response)

    do_GET = serve
    do_POST = serve


def run(*cmd, data=None):
    result = subprocess.run(cmd, input=data, cwd=work, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        raise RuntimeError(result.stderr.decode(errors='replace'))
    return result.stdout


def mock(label):
    cert, key = label + '.crt', label + '.key'
    run('openssl', 'req', '-new', '-x509', '-newkey', 'rsa:2048', '-nodes',
        '-days', '1', '-subj', '/CN=localhost', '-addext', 'subjectAltName=IP:127.0.0.1',
        '-keyout', key, '-out', cert)
    server = HTTPServer(('127.0.0.1', 0), Device)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(work / cert, work / key)
    server.socket = ctx.wrap_socket(server.socket, server_side=True)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


with tempfile.TemporaryDirectory() as directory:
    work = Path(directory)
    run('java', '-m', 'jdk.compiler/com.sun.tools.javac.Main', '-encoding', 'UTF-8',
        '-source', '17', '-target', '17', '-d', '.', SOURCE, ROOT / 'tool/SessionCheck.java',
        ROOT / 'tool/ProviderCheck.java')
    primary, replacement = mock('primary'), mock('replacement')
    try:
        for form, flag in [('pkcs1', '-RSAPublicKey_out'), ('spki', '-pubout')]:
            run('openssl', 'rsa', '-in', 'primary.key', flag, '-out', form + '.pem')
        # A separate JVM isolates the temporary store-only provider.
        run('java', '-cp', '.', 'org.localcast.localst.ProviderCheck')
        sample = base64.b64decode((work / 'provider.b64').read_bytes(), validate=True)
        assert run('openssl', 'pkeyutl', '-decrypt', '-inkey', 'primary.key',
                   '-pkeyopt', 'rsa_padding_mode:pkcs1', data=sample) == b'Localst import check'
        print('PASS: bare PKCS#1 with multiple RSA providers, verified by OpenSSL.')
        der = run('openssl', 'x509', '-in', 'primary.crt', '-outform', 'der')
        run('java', '-cp', '.', 'org.localcast.localst.SessionCheck',
            str(primary.server_port), str(replacement.server_port), hashlib.sha256(der).hexdigest().upper())
        for form in ('pkcs1', 'spki'):
            encrypted = base64.b64decode((work / (form + '.b64')).read_bytes(), validate=True)
            plain = run('openssl', 'pkeyutl', '-decrypt', '-inkey', 'primary.key',
                        '-pkeyopt', 'rsa_padding_mode:pkcs1', data=encrypted)
            assert plain == 'caffè "🪴" \\ '.encode()
        expected = [path for path, _, _ in script]
        assert len(events) == len(expected), events
        pairing = []
        status_tokens = []
        management = []
        reboot_commands = []
        night_commands = []
        for (method, path, tls, mime, body, token), name in zip(events, expected):
            assert path == '/setup/' + name and tls == 'TLSv1.2'
            reads = ('eureka_info', 'scan_results', 'configured_networks', details, paired, bt_status,
                     'supported_locales', 'supported_timezones')
            assert method == ('GET' if name in reads else 'POST')
            if name == bt_status:
                status_tokens.append(token)
            elif name in (paired, bond):
                management.append((name, token))
            elif name != discovery:
                assert token is None
            if method == 'GET' or name == 'scan_wifi':
                assert not body
            else:
                assert mime == 'application/json'
                obj = json.loads(body)
                if name == 'reboot':
                    reboot_commands.append(obj)
                if name == 'assistant/set_night_mode_params':
                    night_commands.append(obj)
                if name == 'set_eureka_info' and 'settings' in obj:
                    assert obj == {'settings': {'locale': 'it', 'country_code': 'IT',
                                                'timezone': 'Europe/Rome', 'time_format': 2}}
                if name == discovery:
                    assert set(obj) == {'enable_discovery'}
                    assert isinstance(obj['enable_discovery'], bool)
                    pairing.append((obj['enable_discovery'], token))
                if name == bond:
                    assert obj == {'mac_address': mac, 'bond': False} and obj['bond'] is False
                if name == 'save_wifi':
                    assert obj == {'keep_hotspot_until_connected': True}
                if name == 'connect_wifi':
                    assert obj['enc_passwd'] == (work / 'pkcs1.b64').read_text()
        assert reboot_commands == [{'params': 'now'}] + [{'params': 'fdr'}] * 3
        assert night_commands == [
            {'enabled': True, 'do_not_disturb': True, 'led_brightness': 0, 'volume': 0,
             'demo_to_user': False, 'windows': [
                 {'length_hours': 8, 'days': list(range(7)), 'start_hour': 22}]},
            {'enabled': False},
        ]
        print('PASS: daily 22:00 to 06:00 night window and separate disable command.')
        assert status_tokens == [None, None, None, None, 'local-test']
        assert pairing == [(True, None), (False, None), (True, None), (True, None),
                           (True, None), (True, 'local-test'), (False, 'local-test')]
        assert management == [(paired, None), (bond, None), (paired, None), (paired, None),
                              (paired, 'local-test'), (bond, 'expired'), (bond, 'local-test'),
                              (paired, 'local-test')]
        print('PASS: reboot and factory reset separated, target checked, no retry after denial or lost reply.')
        print('PASS: optional region reads, denied/empty lists and manual region command.')
        print('PASS: model, discovery status, start/stop, paired list, forget, errors and isolated token.')
        print(f'PASS: {len(events)} HTTPS requests, saved-list checks, retry limits, TLS 1.2, '
              'changed certificate, both RSA key formats and UTF-8.')
    finally:
        for server in (primary, replacement):
            server.shutdown()
            server.server_close()
