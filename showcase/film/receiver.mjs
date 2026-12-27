import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { once } from 'node:events';
import { readFileSync, writeFileSync } from 'node:fs';
import { request } from 'node:https';
import { connect, createServer } from 'node:net';
import { networkInterfaces } from 'node:os';
import { join } from 'node:path';

// The launcher provides a private network, PID namespace and empty /run.
// Never start a receiver for a direct invocation in the host namespace.
export function startReceiver(env) {
  assert.equal(process.pid, 1, 'use showcase/film/render');
  assert.deepEqual(Object.keys(networkInterfaces()), ['lo'], 'expected private loopback');
  const bin = join(process.env.CARGO_TARGET_DIR, 'debug');
  Object.assign(env, {
    SHOWCASE_CAPTURE: join(bin, 'louiselm-capture'),
    LOUISELM_CAPTURE_STATE_DIR: env.XDG_STATE_HOME,
    TOKIO_WORKER_THREADS: '2',
  });
  return spawn(env.SHOWCASE_CAPTURE, ['serve'], {
    cwd: env.HOME, stdio: ['ignore', 'ignore', 'inherit'],
    env: {...env, LOUISELM_RECEIVER_ENABLED: 'true', LOUISELM_PHONE_CONTROL_ENABLED: 'true'},
  });
}

export async function enroll(service, env, project) {
  const deadline = Date.now() + 10000;
  for (;;) {
    const socket = connect(7391, '127.0.0.1');
    try {
      await once(socket, 'connect');
      break;
    } catch (error) {
      if (error.code !== 'ECONNREFUSED' || service.exitCode !== null || Date.now() >= deadline) throw error;
    } finally {
      socket.destroy();
    }
  }
  const cwd = join(env.XDG_STATE_HOME, 'louiselm/capture');
  const options = {cwd, env, encoding: 'utf8', timeout: 10000};
  const [device, receiver] = execFileSync(join(process.env.CARGO_TARGET_DIR, 'debug/pair'), [], options).trim().split(' ');
  const credential = readFileSync(join(cwd, 'fixture-credential'), 'utf8');
  const cli = (verb, ...args) => JSON.parse(execFileSync(env.SHOWCASE_CAPTURE,
    ['phone-control', verb, '--device-id', device, ...args], options));
  const post = (action, data = {}) => new Promise((resolve, reject) => {
    const req = request({
      hostname: 'localhost', family: 4, port: 7391, method: 'POST', signal: AbortSignal.timeout(10000),
      path: '/v1/phone-control/enrollment/' + action, ca: readFileSync(join(cwd, 'tls/receiver-cert.pem')),
      headers: {authorization: 'Bearer ' + credential, 'content-type': 'application/json'},
    }, response => {
      let body = '';
      response.on('data', chunk => body += chunk);
      response.on('end', () => resolve(body));
      response.on('error', reject);
    });
    req.on('error', reject);
    req.end(JSON.stringify({v: 1, type: 'enrollment_' + action, ...data}));
  }).then(JSON.parse);
  const {keys} = JSON.parse(readFileSync(join(env.SHOWCASE_ROOT, 'android/app/src/test/resources/phone-control-v1.json')));
  const {enrollment_id} = cli('start');
  const {matching_code} = await post('offer');
  const submitted = await post('submit', {enrollment_id, matching_code,
    enrolled_key: keys.enrolled.sec1, read_key: keys.read.sec1});
  assert.equal(submitted.type, 'enrollment_pending');
  const grant = cli('approve', '--enrollment-id', enrollment_id, '--enrolled-key', keys.enrolled.sec1,
    '--read-key', keys.read.sec1, '--agent', 'demo', '--project', project, '--group', 'read', '--group', 'operate_sessions');
  assert.equal(grant.type, 'enrollment_approved');
  return {
    LOUISELM_E2E_URL: 'https://localhost:7391', LOUISELM_E2E_DEVICE: device,
    LOUISELM_E2E_RECEIVER: receiver, LOUISELM_E2E_CREDENTIAL: credential, LOUISELM_E2E_GRANT: grant.grant_id,
  };
}

// Acknowledge the selection while Neovim is still waiting. The phone refreshes
// only after the terminal has actually rendered the completed tool and result.
export async function answer(pairing, output, pending, completed) {
  const server = createServer({allowHalfOpen: true});
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  try {
    writeFileSync(join(output, 'phone.json'), JSON.stringify({...pairing,
      LOUISELM_E2E_ANSWER_PORT: String(server.address().port)}), {mode: 0o600});
    const phone = spawn(join(import.meta.dirname, '../phone/render'), ['--film', output], {
      stdio: ['ignore', 'inherit', 'inherit'],
    });
    const done = once(phone, 'exit').then(([code]) => assert.equal(code, 0, 'phone capture failed'));
    const recording = async () => {
      const [socket] = await once(server, 'connection', {signal: AbortSignal.timeout(240000)});
      socket.setTimeout(30000, () => socket.destroy());
      try {
        assert.equal(String((await once(socket, 'data', {signal: AbortSignal.timeout(30000)}))[0]), 'S');
        await pending();
        socket.write('+');
        await completed();
        socket.end('+');
      } finally {
        socket.destroySoon();
      }
    };
    try {
      await Promise.race([recording(), done.then(() => { throw Error('phone skipped recording'); })]);
    } finally {
      // Let Gradle and the phone wrapper finish cleaning their own gate run.
      await done;
    }
  } finally {
    server.close();
  }
}
