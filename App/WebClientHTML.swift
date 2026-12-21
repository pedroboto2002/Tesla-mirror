import Foundation

enum WebClientHTML {
    static func page(webSocketPort: UInt16) -> String {
        template.replacingOccurrences(of: "__WS_PORT__", with: String(webSocketPort))
    }

    private static let template = #"""
<!doctype html>
<html lang="pt">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>ScreenMirror</title>
<style>
  html, body { margin: 0; width: 100%; height: 100%; overflow: hidden; background: #000000; }
  #view { position: fixed; left: 50%; top: 50%; width: 100vw; height: 100vh;
          object-fit: contain; transform: translate(-50%, -50%); z-index: 1; }
  #awake { position: fixed; inset: 0; width: 100%; height: 100%; z-index: 0; }
  #msg { position: fixed; left: 5%; right: 5%; bottom: 12%; z-index: 2; margin: 0;
         color: #ffffff; font: 18px/1.5 system-ui, sans-serif; text-align: center; }
  #full { position: fixed; right: 16px; bottom: 16px; z-index: 3; padding: 12px 18px;
          border: 1px solid #ffffff66; border-radius: 8px; background: #000000cc;
          color: #ffffff; font: 16px system-ui, sans-serif; cursor: pointer;
          transition: opacity .3s; }
  #full.idle:not(:focus-visible) { opacity: 0; }
</style>
</head>
<body>
<canvas id="view"></canvas>
<p id="msg"></p>
<button id="full" type="button">Ecrã inteiro</button>
<script>
'use strict';
const view = document.getElementById('view');
const ctx = view.getContext('2d', { alpha: false, desynchronized: true });
const msg = document.getElementById('msg');
const full = document.getElementById('full');
const ROTATION = { 1: 0, 3: 180, 6: 90, 8: 270 };

let ws = null, decoder = null, codec = '', needKey = true, rotation = 0;
let delay = 500, lastMessage = 0, lastAsk = 0, retry = 0;

function say(text) {
  msg.textContent = text;
  msg.hidden = !text;
}

function setRotation(orientation) {
  const next = ROTATION[orientation] ?? 0;
  if (next === rotation) return;
  rotation = next;
  const sideways = rotation % 180 !== 0;
  view.style.width = sideways ? '100vh' : '100vw';
  view.style.height = sideways ? '100vw' : '100vh';
  view.style.transform = `translate(-50%, -50%) rotate(${rotation}deg)`;
}

function askKeyframe() {
  if (ws?.readyState === WebSocket.OPEN && Date.now() - lastAsk > 1000) {
    lastAsk = Date.now();
    ws.send('k');
  }
}

function resetDecoder() {
  if (decoder && decoder.state !== 'closed') decoder.close();
  decoder = null;
  codec = '';
  needKey = true;
}

function createDecoder() {
  return new VideoDecoder({
    output(frame) {
      if (view.width !== frame.displayWidth || view.height !== frame.displayHeight) {
        view.width = frame.displayWidth;
        view.height = frame.displayHeight;
      }
      ctx.drawImage(frame, 0, 0);
      frame.close();
      say('');
    },
    error(error) {
      console.error(error);
      resetDecoder();
      askKeyframe();
    }
  });
}

function codecFromSPS(data) {
  for (let i = 0; i + 6 < data.length; i++) {
    if (data[i] === 0 && data[i + 1] === 0 && data[i + 2] === 1 && (data[i + 3] & 31) === 7) {
      return 'avc1.' + [...data.subarray(i + 4, i + 7)]
        .map(byte => byte.toString(16).padStart(2, '0')).join('');
    }
  }
  return null;
}

function decode(buffer) {
  const head = new DataView(buffer);
  if (buffer.byteLength <= 16 || head.getUint8(4) !== 1) return;
  const key = head.getUint8(5) === 1;
  const data = new Uint8Array(buffer, 16);
  if (needKey && !key) return;

  try {
    if (key) {
      const wanted = codecFromSPS(data);
      if (!wanted) return;
      if (wanted !== codec || !decoder) {
        resetDecoder();
        decoder = createDecoder();
        decoder.configure({ codec: wanted, optimizeForLatency: true });
        codec = wanted;
      }
      needKey = false;
    } else if (decoder.decodeQueueSize > 240) {
      needKey = true;
      askKeyframe();
      return;
    }
    setRotation(head.getUint8(6));
    decoder.decode(new EncodedVideoChunk({
      type: key ? 'key' : 'delta',
      timestamp: Number(head.getBigUint64(8)),
      data
    }));
  } catch (error) {
    console.error(error);
    resetDecoder();
    askKeyframe();
  }
}

function connect() {
  clearTimeout(retry);
  say('A ligar ao iPhone…');
  lastMessage = Date.now();
  ws = new WebSocket(`ws://${location.hostname}:__WS_PORT__`);
  ws.binaryType = 'arraybuffer';
  ws.onopen = () => {
    delay = 500;
    lastMessage = Date.now();
    say('À espera da transmissão. Inicia-a no iPhone.');
  };
  ws.onmessage = event => {
    lastMessage = Date.now();
    if (typeof event.data !== 'string') decode(event.data);
  };
  ws.onclose = reconnect;
}

function reconnect() {
  clearTimeout(retry);
  if (ws) {
    ws.onopen = ws.onmessage = ws.onclose = null;
    ws.close();
    ws = null;
  }
  resetDecoder();
  say('Ligação perdida. A religar…');
  retry = setTimeout(connect, delay);
  delay = Math.min(delay * 2, 5000);
}

let wakeLock = null, awake = null;
async function keepAwake() {
  if (navigator.wakeLock) {
    try {
      if (!wakeLock || wakeLock.released) wakeLock = await navigator.wakeLock.request('screen');
      return;
    } catch (error) {
      console.warn(error);
    }
  }
  if (!awake) {
    const source = document.createElement('canvas');
    source.width = source.height = 16;
    const paint = source.getContext('2d');
    let tick = 0;
    setInterval(() => {
      paint.fillStyle = (tick ^= 1) ? '#000000' : '#010101';
      paint.fillRect(0, 0, 16, 16);
    }, 500);
    awake = document.createElement('video');
    awake.id = 'awake';
    awake.muted = true;
    awake.playsInline = true;
    awake.srcObject = source.captureStream();
    document.body.prepend(awake);
  }
  awake.play().catch(() => {});
}

let idle = 0;
function showButton() {
  full.classList.remove('idle');
  clearTimeout(idle);
  idle = setTimeout(() => full.classList.add('idle'), 3000);
}

full.addEventListener('click', () => {
  if (document.fullscreenElement) document.exitFullscreen();
  else document.documentElement.requestFullscreen().catch(console.warn);
  keepAwake();
});
document.addEventListener('fullscreenchange', () => {
  full.textContent = document.fullscreenElement ? 'Sair do ecrã inteiro' : 'Ecrã inteiro';
});
document.addEventListener('pointermove', showButton);
document.addEventListener('pointerdown', () => { showButton(); keepAwake(); });
document.addEventListener('visibilitychange', () => {
  if (document.visibilityState === 'visible') keepAwake();
});
showButton();
keepAwake();

if ('VideoDecoder' in window) {
  window.addEventListener('online', reconnect);
  setInterval(() => {
    if (ws && Date.now() - lastMessage > 6000) reconnect();
  }, 2000);
  connect();
} else {
  say(`Este browser bloqueia o WebCodecs em HTTP. No Chrome, abre chrome://flags, procura `
    + `"Insecure origins treated as secure", adiciona ${location.origin} e reinicia o browser.`);
}
</script>
</body>
</html>
"""#
}
