'use strict';

const assert = require('node:assert/strict');
const { EventEmitter } = require('node:events');
const { readFileSync } = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');

const source = readFileSync(path.join(__dirname, 'app-server-proxy.js'), 'utf8');
const handshake = Buffer.from('{"type":"auth","token":"test-token"}\n');

function startProxy() {
  const writes = [];
  const appServer = new EventEmitter();
  appServer.stdin = Object.assign(new EventEmitter(), {
    write(line) { writes.push(line.toString()); return true; },
  });
  appServer.stdout = new EventEmitter();
  let acceptConnection;
  vm.runInNewContext(source, {
    __dirname,
    Buffer,
    console: { log() {}, warn() {}, error() {} },
    process: { env: { APP_SERVER_PROXY_TOKEN: 'test-token' }, on() {}, hrtime: process.hrtime },
    setTimeout,
    clearTimeout,
    require(name) {
      if (name === 'node:net') {
        return { createServer(accept) { acceptConnection = accept; return { listen() {} }; } };
      }
      if (name === 'node:child_process') return { spawn: () => appServer };
      return require(name);
    },
  });
  const socket = Object.assign(new EventEmitter(), {
    destroy(error) { throw error; },
  });
  acceptConnection(socket);
  return { socket, writes };
}

test('authenticates and buffers a coalesced partial JSONL request', () => {
  const { socket, writes } = startProxy();
  const request = Buffer.from(JSON.stringify({ id: 1, method: 'turn/start', params: {
    input: [{ type: 'text', text: 'a'.repeat(9000) + '🌍' }],
  } }) + '\n');
  const split = request.indexOf(Buffer.from('🌍')) + 2;
  socket.emit('data', Buffer.concat([handshake, request.subarray(0, split)]));
  assert.deepEqual(writes, []);
  socket.emit('data', request.subarray(split));
  assert.deepEqual(writes, [request.toString()]);
});

test('preserves UTF-8 and int64 IDs in gateway replies across chunks', () => {
  const { socket, writes } = startProxy();
  socket.emit('data', handshake);
  const reply = Buffer.from('{"id":9007199254740993,"result":{"answer":"café"}}\n');
  const split = reply.indexOf(Buffer.from('é')) + 1;
  socket.emit('data', reply.subarray(0, split));
  assert.deepEqual(writes, []);
  socket.emit('data', reply.subarray(split));
  assert.deepEqual(writes, [reply.toString()]);
});
