// Install isolated dependencies, then run:
// npm install --prefix /tmp/veloce-perf express
// NODE_PATH=/tmp/veloce-perf/node_modules node tests/benchmark.cjs
const http = require('node:http');
const { performance } = require('node:perf_hooks');
const { spawn } = require('node:child_process');
const fs = require('node:fs');
const express = spawn(process.execPath, ['tests/benchmark-express.cjs'], { stdio: ['ignore', 'ignore', 'inherit'] });
const lua = spawn('lua', ['tests/benchmark.lua'], { stdio: ['ignore', 'ignore', 'inherit'] });
const results = [];
const velocePort = Number(process.env.VELOCE_BENCH_PORT || 38082);
const seconds = Number(process.env.VELOCE_BENCH_SECONDS || 3);
const repeats = Number(process.env.VELOCE_BENCH_REPEATS || 3);
const keepAlive = process.env.VELOCE_BENCH_KEEPALIVE === '1';
const run = async (port, path, duration) => {
  const start = performance.now(), deadline = start + duration * 1000;
  const latencies = [];
  let errors = 0, timeouts = 0, non2xx = 0;
  const agent = keepAlive ? new http.Agent({ keepAlive: true, maxSockets: 32 }) : false;
  const expected = path === '/text' ? 'Hello, World!'
    : path === '/json' ? '{"message":"Hello, World!"}' : '42';
  await Promise.all(Array.from({ length: 32 }, async () => {
    while (performance.now() < deadline) {
      const began = performance.now();
      await new Promise(resolve => {
        const req = http.get({ hostname: '127.0.0.1', port, path, agent }, res => {
          let body = '';
          res.on('data', chunk => { body += chunk; });
          res.on('end', () => {
            if (res.statusCode !== 200) non2xx++;
            else if (body !== expected) errors++;
            else latencies.push(performance.now() - began);
            resolve();
          });
          res.on('error', () => { errors++; resolve(); });
        });
        req.setTimeout(2000, () => { timeouts++; req.destroy(); });
        req.on('error', () => { errors++; resolve(); });
      });
    }
  }));
  if (agent) agent.destroy();
  latencies.sort((a, b) => a - b);
  return { rps: latencies.length / ((performance.now() - start) / 1000),
    p99: latencies[Math.floor(latencies.length * .99)] || 0, errors, timeouts, non2xx };
};
(async () => {
  try {
    await new Promise(r => setTimeout(r, 1200));
    for (const path of ['/text', '/json', '/users/42']) {
      await run(velocePort, path, 1); await run(38083, path, 1);
      for (let repeat = 0; repeat < repeats; repeat++) {
        for (const [name, port] of (repeat % 2 ? [['express', 38083], ['veloce', velocePort]]
          : [['veloce', velocePort], ['express', 38083]])) {
          const row = { name, path, repeat, ...await run(port, path, seconds) };
          results.push(row); console.log(JSON.stringify(row));
        }
      }
    }
    fs.writeFileSync(process.env.VELOCE_BENCH_OUTPUT || '/tmp/veloce-benchmark.json',
      JSON.stringify({ node: process.version, express: require('express/package.json').version,
        workers: Number(process.env.VELOCE_BENCH_WORKERS || 4),
        connections: 32, seconds, repeats, connection: keepAlive ? 'keep-alive' : 'close', results }, null, 2));
  } finally { lua.kill(); express.kill(); }
})().catch(err => { console.error(err); process.exitCode = 1; });
