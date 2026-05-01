# Testing Methodology: How We Diagnosed the IIS WebSocket Proxy Bug

This document walks through the exact testing process used to identify why IIS/ARR fails to proxy WebSocket connections for Python Shiny applications. The methodology is reproducible and applicable to any WebSocket-based application behind IIS.

---

## The Symptom

The Shiny application loads its HTML and static assets through IIS (HTTP works), but the page never becomes interactive — no stock data appears, no charts render. The app appears "stuck" after the initial page load.

---

## Step 1: Verify HTTP Proxying Works

**Tool:** `curl.exe`

```powershell
curl.exe -s -D - -o /dev/null --max-time 5 http://localhost/stock_explorer/
```

**Expected output:**
```
HTTP/1.1 200 OK
Content-Type: text/html; charset=utf-8
Server: Microsoft-IIS/10.0
X-Powered-By: ARR/3.0
```

**What this tells us:**
- `200 OK` = IIS is forwarding the request to uvicorn and returning the response
- `X-Powered-By: ARR/3.0` = ARR is doing the proxying (not a static file being served)
- If you see `Server: Microsoft-IIS/10.0` without `X-Powered-By: ARR/3.0`, IIS is serving a static file from the physical path — the rewrite rule isn't active

**Conclusion:** HTTP proxying works. The problem is specific to WebSocket.

---

## Step 2: Test WebSocket Upgrade via curl

**Tool:** `curl.exe` with WebSocket upgrade headers

```powershell
curl.exe -v --max-time 5 `
  -H "Upgrade: websocket" `
  -H "Connection: Upgrade" `
  -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" `
  -H "Sec-WebSocket-Version: 13" `
  http://localhost/stock_explorer/websocket/
```

**Expected output:**
```
< HTTP/1.1 101 Switching Protocols
< Upgrade: websocket
< Server: uvicorn
< Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=
< Connection: Upgrade
```

**What this tells us:**
- `101 Switching Protocols` = the WebSocket upgrade handshake succeeds
- curl received some binary data (WebSocket frames) after the upgrade
- This means the problem isn't the upgrade itself — it's what happens AFTER the upgrade

**Important:** curl doesn't implement the WebSocket protocol — it just reads raw TCP bytes after the upgrade. So curl "working" doesn't mean WebSocket actually works. We need a real WebSocket client.

---

## Step 3: Test with a Real WebSocket Client (Node.js)

**Tool:** Node.js with the `ws` library

Install the test dependency:
```powershell
npm install ws
```

Create `test-ws.js`:
```javascript
const WebSocket = require('ws');

// Test through IIS
const ws = new WebSocket('ws://localhost:80/stock_explorer/websocket/');

ws.on('open', () => {
    console.log('IIS WS: OPEN');
});

ws.on('message', (data) => {
    console.log('IIS WS: MESSAGE: ' + data.toString().substring(0, 100));
});

ws.on('error', (err) => {
    console.log('IIS WS: ERROR: ' + err.message);
});

ws.on('close', (code, reason) => {
    console.log('IIS WS: CLOSED code=' + code + ' reason=' + reason);
});

// Also test direct to uvicorn for comparison
const ws2 = new WebSocket('ws://localhost:8000/websocket/');

ws2.on('open', () => {
    console.log('DIRECT WS: OPEN');
});

ws2.on('message', (data) => {
    console.log('DIRECT WS: MESSAGE: ' + data.toString().substring(0, 100));
});

ws2.on('close', (code, reason) => {
    console.log('DIRECT WS: CLOSED code=' + code + ' reason=' + reason);
});

setTimeout(() => { process.exit(0); }, 5000);
```

Run it:
```powershell
node test-ws.js
```

**Actual output:**
```
DIRECT WS: OPEN
IIS WS: OPEN
IIS WS: CLOSED code=1006 reason=
DIRECT WS: MESSAGE: {"config": {"workerId": "", "sessionId": "...", "user": null}}
```

**What this tells us:**
- Direct to uvicorn: opens, receives messages ✅
- Through IIS: opens (upgrade succeeds), then **immediately closes with code 1006** ❌
- Code 1006 = "abnormal closure" — no close frame was sent, the connection just died

**Conclusion:** The WebSocket upgrade succeeds but frame relay fails. Something between the 101 response and the first data frame is breaking the connection.

---

## Step 4: Compare Response Headers (The Key Insight)

**Tool:** Node.js `http` module for raw upgrade inspection

Create `test-headers.js`:
```javascript
const http = require('http');

function testUpgrade(host, port, label) {
    const options = {
        hostname: host,
        port: port,
        path: '/websocket/',
        method: 'GET',
        headers: {
            'Upgrade': 'websocket',
            'Connection': 'Upgrade',
            'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==',
            'Sec-WebSocket-Version': '13',
            'Sec-WebSocket-Extensions': 'permessage-deflate; client_max_window_bits'
        }
    };

    const req = http.request(options);
    req.on('upgrade', (res, socket, head) => {
        console.log(`\n${label}:`);
        console.log(`  Status: ${res.statusCode}`);
        console.log(`  Sec-WebSocket-Extensions: ${res.headers['sec-websocket-extensions'] || 'NONE'}`);
        console.log(`  All headers: ${JSON.stringify(res.headers, null, 4)}`);
        socket.destroy();
    });
    req.on('error', (e) => console.log(`${label} error: ${e.message}`));
    req.end();
}

testUpgrade('127.0.0.1', 8000, 'Direct to uvicorn');
setTimeout(() => testUpgrade('localhost', 80, 'Through IIS'), 1000);
setTimeout(() => process.exit(0), 3000);
```

Run it:
```powershell
node test-headers.js
```

**Actual output:**
```
Direct to uvicorn:
  Status: 101
  Sec-WebSocket-Extensions: permessage-deflate
  All headers: {
      "upgrade": "websocket",
      "connection": "Upgrade",
      "sec-websocket-accept": "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=",
      "sec-websocket-extensions": "permessage-deflate",
      "server": "uvicorn"
  }

Through IIS:
  Status: 101
  Sec-WebSocket-Extensions: NONE
  All headers: {
      "upgrade": "websocket",
      "connection": "Upgrade",
      "sec-websocket-accept": "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=",
      "server": "uvicorn"
  }
```

**What this tells us:**
- Direct: uvicorn responds with `Sec-WebSocket-Extensions: permessage-deflate` (agrees to compress)
- Through IIS: the `Sec-WebSocket-Extensions` header is **completely missing** from the response

**This is the smoking gun.** IIS is stripping the extensions header. The client thinks no compression was negotiated, but uvicorn thinks it was. Uvicorn sends compressed frames; the client can't parse them.

---

## Step 5: Confirm the Hypothesis (Controlled Experiment)

**Tool:** Node.js `ws` library with `perMessageDeflate` option

Create `test-deflate.js`:
```javascript
const WebSocket = require('ws');

// Test 1: Through IIS WITHOUT requesting compression
const ws1 = new WebSocket('ws://localhost:80/stock_explorer/websocket/', {
    perMessageDeflate: false  // Don't offer compression
});

ws1.on('open', () => console.log('NO DEFLATE: OPEN'));
ws1.on('message', (data) => console.log('NO DEFLATE: MESSAGE: ' + data.toString().substring(0, 80)));
ws1.on('close', (code) => console.log('NO DEFLATE: CLOSED code=' + code));

// Test 2: Through IIS WITH compression (browser default)
const ws2 = new WebSocket('ws://localhost:80/stock_explorer/websocket/', {
    perMessageDeflate: true  // Offer compression (this is what browsers do)
});

ws2.on('open', () => console.log('WITH DEFLATE: OPEN'));
ws2.on('message', (data) => console.log('WITH DEFLATE: MESSAGE: ' + data.toString().substring(0, 80)));
ws2.on('close', (code) => console.log('WITH DEFLATE: CLOSED code=' + code));

setTimeout(() => { ws1.close(); ws2.close(); process.exit(0); }, 5000);
```

Run it:
```powershell
node test-deflate.js
```

**Actual output:**
```
NO DEFLATE: OPEN
NO DEFLATE: MESSAGE: {"config": {"workerId": "", "sessionId": "...", "user": null}}
WITH DEFLATE: OPEN
WITH DEFLATE: CLOSED code=1006
```

**What this tells us:**
- Without `permessage-deflate`: WebSocket through IIS **works perfectly**
- With `permessage-deflate` (browser default): WebSocket through IIS **fails immediately**

**This confirms the root cause beyond any doubt.** The problem is specifically the `permessage-deflate` extension negotiation being broken by IIS stripping the response header.

---

## Step 6: Verify the Fix

**Tool:** Same Node.js test, but with uvicorn started differently

Stop uvicorn and restart with compression disabled:
```powershell
.venv\Scripts\python.exe -m uvicorn app:app --host 127.0.0.1 --port 8000 `
    --ws-per-message-deflate false --root-path /stock_explorer
```

Run the same test again:
```powershell
node test-deflate.js
```

**Output after fix:**
```
NO DEFLATE: OPEN
NO DEFLATE: MESSAGE: {"config": {"workerId": "", "sessionId": "...", "user": null}}
WITH DEFLATE: OPEN
WITH DEFLATE: MESSAGE: {"config": {"workerId": "", "sessionId": "...", "user": null}}
```

**Both work now.** When uvicorn doesn't negotiate compression, there's no mismatch for IIS to cause.

---

## Step 7: Browser Verification

**Tool:** Chrome DevTools (or Chrome DevTools MCP for automation)

1. Open `http://localhost/stock_explorer/` in Chrome
2. Open DevTools → Network tab
3. Filter by "WS" (WebSocket)
4. Refresh the page

**What to look for:**
- A WebSocket connection to `/stock_explorer/websocket/` with status `101`
- In the Messages tab: you should see JSON messages flowing (session config, input values, output updates)
- If you see the connection appear and immediately close (red), the fix isn't applied

**With the fix applied:** The app loads fully — stock prices, charts, data tables all render. Selecting a different stock ticker triggers a reactive update through the WebSocket connection.

---

## Summary of the Diagnostic Process

| Step | Tool | What It Reveals |
|------|------|-----------------|
| 1 | curl (HTTP) | HTTP proxy works, problem is WebSocket-specific |
| 2 | curl (upgrade headers) | WebSocket upgrade (101) succeeds |
| 3 | Node.js ws client | Connection opens then immediately dies (code 1006) |
| 4 | Node.js raw HTTP upgrade | IIS strips `Sec-WebSocket-Extensions` response header |
| 5 | ws client ± perMessageDeflate | Confirms deflate negotiation is the exact failure point |
| 6 | ws client + fixed uvicorn | Confirms `--ws-per-message-deflate false` resolves it |
| 7 | Browser | Full end-to-end verification |

---

## Key Takeaways for Debugging WebSocket Proxy Issues

1. **HTTP working doesn't mean WebSocket works.** Always test WebSocket separately.

2. **curl is misleading for WebSocket.** It shows the upgrade succeeds but can't tell you if frame relay works. Use a real WebSocket client (Node.js `ws`, Python `websockets`, or browser DevTools).

3. **Compare direct vs proxied connections.** If direct works but proxied doesn't, the proxy is modifying something. Compare response headers side-by-side.

4. **Code 1006 means "abnormal closure."** The connection died without a proper close frame. This usually means a protocol-level mismatch (like compression disagreement) or the proxy dropped the connection.

5. **Isolate variables with controlled experiments.** The `perMessageDeflate: true` vs `false` test definitively proved the root cause in one step. Design tests that change exactly one variable.

6. **Check what the proxy strips or modifies.** Reverse proxies often modify headers. Comparing the full header set between direct and proxied responses reveals what's being changed.

---

## Tools Used

| Tool | Purpose | Install |
|------|---------|---------|
| `curl.exe` | HTTP testing, header inspection | Built into Windows 10+ |
| Node.js | WebSocket client testing | https://nodejs.org |
| `ws` npm package | WebSocket library for Node.js | `npm install ws` |
| Chrome DevTools | Browser-level WebSocket inspection | Built into Chrome |
| PowerShell | IIS configuration and service management | Built into Windows |
