// The 3D parcel behind the front page. It follows the scroll, and the send card through three events that send.js
// dispatches on #send: "odin-files" ({ type }[]), "odin-progress" (0..1, 0 = not sending) and "odin-sent".
// Decoration only: home.js loads it after the page, and the page works without it.
import * as THREE from 'three';
import { RoomEnvironment } from 'three/examples/jsm/environments/RoomEnvironment.js';
import { RoundedBoxGeometry } from 'three/examples/jsm/geometries/RoundedBoxGeometry.js';
import { mergeGeometries } from 'three/examples/jsm/utils/BufferGeometryUtils.js';

/* global STICKERS -- the app's sticker SVGs, put in by build.mjs */
const TITLE = "'Archivo Expanded'";
const WORDS = [['tiger', '#ffd84d'], ['taco', '#7ce7ff'], ['squad', '#ff9ccb'], ['bunch', '#9dffb0'], ['latch', '#c9b5ff']];

// ---- Maths -----------------------------------------------------------------

const clamp = (x, a = 0, b = 1) => Math.min(b, Math.max(a, x));
const lerp = (a, b, t) => a + (b - a) * t;
const smooth = (a, b, x) => {
  const t = clamp((x - a) / (b - a));
  return t * t * (3 - 2 * t);
};
/** Moves a towards b, the same at any frame rate. */
const damp = (a, b, rate, dt) => lerp(a, b, 1 - Math.exp(-rate * dt));
/** 0 to 1 with one overshoot. */
const spring = (t) => (t >= 1 ? 1 : 1 - Math.exp(-6 * t) * Math.cos(9 * t));
/** The values at x between keyframes [x, number[]], eased. */
function keyframes(x, keys) {
  if (x <= keys[0][0]) return keys[0][1];
  for (let i = 1; i < keys.length; i++) {
    const [x0, a] = keys[i - 1];
    const [x1, b] = keys[i];
    if (x <= x1) return a.map((v, j) => lerp(v, b[j], smooth(x0, x1, x)));
  }
  return keys[keys.length - 1][1];
}

// ---- Shapes and textures ---------------------------------------------------

function canvas(w, h, draw) {
  const c = document.createElement('canvas');
  c.width = w;
  c.height = h;
  draw(c.getContext('2d'), w, h);
  return c;
}

function texture(source, colour = true) {
  const t = new THREE.CanvasTexture(source);
  if (colour) t.colorSpace = THREE.SRGBColorSpace;
  t.anisotropy = 8;
  return t;
}

function shadow(object) {
  object.traverse((m) => {
    m.castShadow = m.receiveShadow = !!m.isMesh;
  });
  return object;
}

function roundedRect(w, h, r) {
  const x = w / 2;
  const y = h / 2;
  const k = r * 0.45; // a little squarer than a circle, like iOS corners
  return new THREE.Shape()
    .moveTo(-x + r, -y).lineTo(x - r, -y).bezierCurveTo(x - k, -y, x, -y + k, x, -y + r)
    .lineTo(x, y - r).bezierCurveTo(x, y - k, x - k, y, x - r, y)
    .lineTo(-x + r, y).bezierCurveTo(-x + k, y, -x, y - k, -x, y - r)
    .lineTo(-x, -y + r).bezierCurveTo(-x, -y + k, -x + k, -y, -x + r, -y);
}

/** Draws the stickers once. Returns make(name, size): a thick die-cut sticker, about 1 unit wide, facing +z. */
async function stickerMaker() {
  const plane = new THREE.PlaneGeometry(1.12, 1.12);
  const slices = Array.from({ length: 9 }, (_, i) => plane.clone().translate(0, 0, -0.033 + i * 0.008));
  const layers = mergeGeometries(slices);
  for (const s of slices) s.dispose();
  const materials = {};
  await Promise.all(
    Object.entries(STICKERS).map(async ([name, { silhouette, art }]) => {
      const image = new Image();
      image.src = `data:image/svg+xml,${encodeURIComponent(
        `<svg xmlns="http://www.w3.org/2000/svg" viewBox="-6 -6 112 112" width="512" height="512"><path d="${silhouette}" fill="#fff" stroke="#fff" stroke-width="9" stroke-linejoin="round"/>${art}</svg>`,
      )}`;
      await new Promise((ok, no) => {
        image.onload = ok;
        image.onerror = no;
      });
      const front = canvas(512, 512, (g) => g.drawImage(image, 0, 0));
      const alpha = canvas(512, 512, (g) => { // white where the sticker is, black around it
        g.drawImage(image, 0, 0);
        g.globalCompositeOperation = 'source-in';
        g.fillStyle = '#fff';
        g.fillRect(0, 0, 512, 512);
        g.globalCompositeOperation = 'destination-over';
        g.fillStyle = '#000';
        g.fillRect(0, 0, 512, 512);
      });
      const cut = { alphaTest: 0.5, alphaToCoverage: true };
      materials[name] = [
        new THREE.MeshStandardMaterial({ ...cut, alphaMap: texture(alpha, false), roughness: 0.55, side: THREE.DoubleSide }),
        new THREE.MeshStandardMaterial({ ...cut, map: texture(front), roughness: 0.38 }),
      ];
    }),
  );
  return (name, size) => {
    const sticker = new THREE.Group();
    const face = new THREE.Mesh(plane, materials[name][1]);
    face.position.z = 0.0365;
    sticker.add(new THREE.Mesh(layers, materials[name][0]), face);
    sticker.scale.setScalar(size);
    return shadow(sticker);
  };
}

/** A word on a thick rounded chip. */
function wordChip(word, colour) {
  const h = 0.52;
  const d = 0.16;
  const bevel = d * 0.3;
  let textWidth = 0;
  canvas(2, 2, (g) => {
    g.font = `800 100px ${TITLE}`;
    textWidth = g.measureText(word).width / 100;
  });
  const w = textWidth * h * 0.56 + h * 0.62;
  const map = texture(
    canvas(Math.ceil((w * 256) / h), 256, (g, cw, ch) => {
      g.fillStyle = colour;
      g.fillRect(0, 0, cw, ch);
      g.font = `800 ${ch * 0.56}px ${TITLE}`;
      g.fillStyle = '#141118';
      g.textAlign = 'center';
      g.fillText(word, cw / 2, ch * 0.655);
    }),
  );
  const body = new THREE.ExtrudeGeometry(roundedRect(w - bevel * 2, h - bevel * 2, h * 0.34 - bevel), {
    depth: d - bevel * 2, bevelSize: bevel, bevelThickness: bevel, bevelSegments: 4, curveSegments: 14,
  }).translate(0, 0, -d / 2 + bevel);
  const label = new THREE.ShapeGeometry(roundedRect(w - bevel * 2, h - bevel * 2, h * 0.34 - bevel), 16);
  const { position, uv } = label.attributes;
  for (let i = 0; i < position.count; i++) uv.setXY(i, position.getX(i) / w + 0.5, position.getY(i) / h + 0.5);
  const front = new THREE.Mesh(label, new THREE.MeshStandardMaterial({ map, roughness: 0.45 }));
  front.position.z = d / 2 + 0.002;
  const chip = new THREE.Group();
  chip.add(new THREE.Mesh(body, new THREE.MeshStandardMaterial({ color: colour, roughness: 0.45 })), front);
  return shadow(chip);
}

/** The cardboard box, 1.6 x 1.1 x 1.6, standing on y = 0. set(open, tape): 0 to 1 each. */
function cardboardBox() {
  const w = 1.6;
  const h = 1.1;
  const thick = 0.035;
  const kraft = canvas(512, 512, (g) => {
    g.fillStyle = '#dba566';
    g.fillRect(0, 0, 512, 512);
    for (let i = 0; i < 9000; i++) {
      g.fillStyle = i % 2 ? `rgba(120,70,25,${Math.random() * 0.1})` : `rgba(255,225,180,${Math.random() * 0.13})`;
      g.fillRect(Math.random() * 512, Math.random() * 512, 2 + Math.random() * 14, 1);
    }
  });
  const print = canvas(1024, 704, (g) => {
    g.drawImage(kraft, 0, 0, 1024, 704);
    g.fillStyle = g.strokeStyle = '#5b3410';
    g.font = `800 96px ${TITLE}`;
    g.fillText('odin', 70, 632);
    g.lineWidth = 12;
    g.lineCap = g.lineJoin = 'round';
    g.beginPath();
    for (const x of [800, 900]) { // "this side up"
      g.moveTo(x, 630); g.lineTo(x, 545);
      g.moveTo(x - 28, 575); g.lineTo(x, 545); g.lineTo(x + 28, 575);
    }
    g.moveTo(765, 655); g.lineTo(935, 655);
    g.stroke();
  });
  const kraftMap = texture(kraft);
  const outer = new THREE.MeshStandardMaterial({ map: kraftMap, roughness: 0.88 });
  const inner = new THREE.MeshStandardMaterial({ map: kraftMap, color: 0xc49a70, roughness: 0.95 });
  const printed = new THREE.MeshStandardMaterial({ map: texture(print), roughness: 0.88 });
  const tapeMaterial = new THREE.MeshStandardMaterial({ color: '#ff7a2f', roughness: 0.32 });
  const panel = (x, y, z, m) => new THREE.Mesh(new RoundedBoxGeometry(x, y, z, 2, 0.012), m);

  const box = new THREE.Group();
  const floor = panel(w, thick, w, inner);
  floor.position.y = thick / 2;
  box.add(floor);
  const flaps = []; // two long ones meet in the middle, two short ones fold under them
  for (let i = 0; i < 4; i++) {
    const long = i % 2 === 0;
    const side = new THREE.Group();
    side.rotation.y = (i * Math.PI) / 2;
    const wall = panel(long ? w : w - thick * 2, h, thick, outer);
    wall.position.set(0, h / 2, w / 2 - thick / 2);
    side.add(wall);
    if (long) {
      const face = new THREE.Mesh(new THREE.PlaneGeometry(w - 0.03, h - 0.03), printed);
      face.position.set(0, h / 2, w / 2 + 0.001);
      side.add(face);
    }
    const length = long ? w / 2 : w * 0.42;
    const hinge = new THREE.Group();
    hinge.position.set(0, h + (long ? thick * 0.5 : -thick * 0.4), w / 2);
    const flap = panel(long ? w : w - thick * 2.4, thick * 0.8, length, outer);
    flap.position.z = -length / 2;
    hinge.add(flap);
    side.add(hinge);
    box.add(side);
    flaps.push([hinge, long]);
  }
  const strip = new THREE.Mesh(new THREE.BoxGeometry(w + 0.02, 0.012, 0.3), tapeMaterial);
  const ends = [-1, 1].map((x) => {
    const end = new THREE.Mesh(new THREE.BoxGeometry(0.012, 0.36, 0.3), tapeMaterial);
    end.position.set(x * (w / 2 + 0.006), h - 0.13, 0);
    return end;
  });
  box.add(strip, ...ends);

  const set = (open, tape) => {
    for (const [hinge, long] of flaps) {
      hinge.rotation.x = clamp(long ? open * 1.6 : open * 1.6 - 0.6) * (long ? 2.35 : 2.1);
    }
    strip.visible = tape > 0.01;
    strip.scale.x = Math.max(0.001, tape);
    strip.position.set((-(1 - tape) * w) / 2, h + thick * 0.9 + 0.006, 0);
    ends[0].visible = tape > 0.05;
    ends[1].visible = tape > 0.97;
  };
  return { box: shadow(box), set };
}

/** The app's three glows, slowly drifting behind everything. home.css draws a still version of them. */
function glow() {
  const mesh = new THREE.Mesh(
    new THREE.PlaneGeometry(2, 2),
    new THREE.ShaderMaterial({
      depthTest: false,
      depthWrite: false,
      uniforms: { t: { value: 0 }, p: { value: 0 }, a: { value: 1 } },
      vertexShader: 'varying vec2 u; void main(){ u = uv; gl_Position = vec4(position.xy, 0., 1.); }',
      fragmentShader: `varying vec2 u; uniform float t, p, a;
        float hash(vec2 v){ return fract(sin(dot(v, vec2(12.9898, 78.233))) * 43758.5453); }
        float blob(vec2 c, float r){ vec2 d = (u - c) * vec2(a, 1.); return exp(-dot(d, d) / (r * r)); }
        void main(){
          vec3 c = vec3(.012, .009, .02);
          c += vec3(.30, .21, .66) * blob(vec2(.12 + .5 * sin(p * .9), .95 - .08 * p + .05 * sin(t * .3)), .55);
          c += vec3(.03, .36, .21) * blob(vec2(1. - .175 * p, .45 + .1 * cos(t * .23)), .42);
          c += vec3(.42, .1, .25) * blob(vec2(.3 + .25 * p, -.05 + .05 * sin(t * .2)), .4);
          gl_FragColor = vec4(c + (hash(gl_FragCoord.xy) - .5) / 90., 1.);
        }`,
    }),
  );
  mesh.frustumCulled = false;
  mesh.renderOrder = -10;
  return mesh;
}

// ---- The scene -------------------------------------------------------------

// Where the box stands for each section: x, y, scale, turn. For a wide window, then for a phone.
const TURN = 0.62;
const WIDE = [
  [0, [0.05, -1.95, 1.05, TURN]], [1, [1.75, -0.85, 1.25, TURN + 1.4]], [2, [-1.75, -0.75, 1.05, TURN + 3.14]],
  [3, [1.8, -1.35, 1.15, TURN + 6.28]], [4, [2.45, 0.55, 0.55, TURN + 6.28]],
];
const TALL = [
  [0, [0, -0.55, 0.62, TURN]], [1, [0, 0.35, 0.82, TURN + 1.4]], [2, [0, 0.75, 0.6, TURN + 3.14]],
  [3, [0, 0.1, 0.68, TURN + 6.28]], [4, [0, 0.75, 0.55, TURN + 6.28]],
];
const CHIPS_WIDE = [[-3.05, 1.7], [-1.35, 2], [-0.35, 1.25], [-3.15, -0.75], [-0.45, -1.05]];
const CHIPS_TALL = [[-0.62, 1.95], [0.45, 1.72], [-0.58, 0.42], [0.6, 0.2], [0, 2.4]];
const FLOATING = [
  ['photo', [-1.75, 2.1, 0.3], 0.92], ['film', [1.75, 2.75, -0.2], 0.92], ['doc', [0.55, 2.05, -0.7], 0.8],
  ['heart', [-1.05, 1.15, 1.15], 0.5], ['camera', [3.1, 1.95, -0.9], 0.74], ['folder', [2.15, 1.25, 0.2], 0.78],
  ['star', [1.05, 1.5, 1.1], 0.4],
];

function stickerFor(file) {
  const type = String(file?.type ?? '');
  if (type.startsWith('image/')) return 'photo';
  if (type.startsWith('video/')) return 'film';
  return type.includes('zip') ? 'folder' : 'doc';
}

/** Draws on `el` until the page goes away. Throws when the browser has no WebGL. */
export async function start(el) {
  const renderer = new THREE.WebGLRenderer({ canvas: el, antialias: true, powerPreference: 'high-performance' });
  let makeSticker;
  try {
    [makeSticker] = await Promise.all([stickerMaker(), document.fonts.load(`800 40px ${TITLE}`).catch(() => {})]);
  } catch (e) {
    renderer.dispose();
    throw e;
  }
  renderer.toneMapping = THREE.NeutralToneMapping;
  renderer.shadowMap.enabled = true;
  renderer.shadowMap.type = THREE.VSMShadowMap; // PCF needs depth comparison samplers: without them (iOS Simulator) all is in shadow
  const scene = new THREE.Scene();
  const camera = new THREE.PerspectiveCamera(30, 1, 0.1, 200);
  let envRT = null;
  const buildEnv = () => {
    envRT?.dispose();
    const pmrem = new THREE.PMREMGenerator(renderer);
    const room = new RoomEnvironment();
    envRT = pmrem.fromScene(room, 0.03);
    scene.environment = envRT.texture;
    room.dispose();
    pmrem.dispose();
  };
  buildEnv();
  scene.environmentIntensity = 0.32;

  const key = new THREE.DirectionalLight(0xfff4e8, 2.5);
  key.position.set(-3, 7, 5);
  key.castShadow = true;
  key.shadow.mapSize.set(1024, 1024);
  key.shadow.radius = 3;
  key.shadow.blurSamples = 8;
  Object.assign(key.shadow.camera, { left: -4, right: 4, top: 4, bottom: -4, far: 20 });
  key.shadow.bias = -0.0006;
  key.shadow.normalBias = 0.02;
  const violet = new THREE.PointLight(0x8b6cff, 30, 14);
  violet.position.set(-3, 1.5, -2.5);
  const green = new THREE.PointLight(0x2fe6a0, 18, 14);
  green.position.set(3.4, 0.5, -1.5);
  const sky = glow();
  scene.add(sky, key, violet, green);

  const rig = new THREE.Group();
  const { box, set } = cardboardBox();
  const lock = makeSticker('lock', 0.74); // on the end of the tape, like a seal
  lock.position.set(-0.87, 0.66, 0);
  lock.rotation.y = -Math.PI / 2;
  box.add(lock);
  rig.add(box);
  scene.add(rig);

  // Each sticker floats, drops into the box, then jumps out for the receiver.
  const floating = FLOATING.map(([name, home, size], i) => {
    const mesh = makeSticker(name, size);
    rig.add(mesh);
    const a = (i / 7) * Math.PI * 2 + 0.4;
    const out = [Math.cos(a) * (1.5 + (i % 2) * 0.5), 1.75 + (i % 3) * 0.62, Math.sin(a) * 0.7 + 0.3];
    return { mesh, size, home, out, tilt: ((i * 37) % 11) / 11 - 0.5, spin: 0, speed: 0 };
  });
  const chips = WORDS.map(([word, colour]) => {
    const chip = wordChip(word, colour);
    scene.add(chip);
    return chip;
  });

  const calmQuery = matchMedia('(prefers-reduced-motion: reduce)');

  // ---- What the send card is doing
  let falling = []; // the visitor's own files, dropping into the box
  let wanted = !document.getElementById('send-sending')?.hidden
    ? Math.max(0.6, Number(document.getElementById('send-bar')?.value) || 0)
    : 0; // 0: open. To 0.6: files go in and the flaps close (encrypting). To 1: the tape goes on (uploading).
  let packed = 0; // follows `wanted`, so a quick upload still shows every step
  let sent = false;
  let gone = 0; // 0 to 1: the box flies away
  let renderStill = () => {};
  const card = document.getElementById('send');
  if (card) {
    card.addEventListener('odin-files', ({ detail }) => {
      if (calmQuery.matches || !Array.isArray(detail)) return;
      detail.slice(0, 8).forEach((file, i) => {
        const mesh = makeSticker(stickerFor(file), 0.7);
        rig.add(mesh);
        falling.push({ mesh, t: -i * 0.14, x: ((i % 3) - 1) * 0.3 });
      });
      while (falling.length > 16) rig.remove(falling.shift().mesh);
    });
    card.addEventListener('odin-progress', ({ detail }) => {
      const n = Number(detail);
      if (!Number.isFinite(n)) return;
      if (n <= 0 && sent && gone > 0.5) packed = 0; // it comes back empty
      wanted = n <= 0 ? 0 : Math.max(0.6, clamp(n));
      sent = false;
      if (calmQuery.matches) renderStill();
    });
    card.addEventListener('odin-sent', () => {
      wanted = 1;
      sent = true;
      if (calmQuery.matches) renderStill();
    });
  }

  // ---- Window, scroll and pointer
  const tallQuery = matchMedia('(max-aspect-ratio: 1/1)'); // the same as in home.css
  const sections = [...document.querySelectorAll('[data-scene]')];
  let middles = [];
  let lastTop = 0;
  let width = 0;
  let height = 0;
  let ratio = Math.min(devicePixelRatio, 2);
  const measure = () => {
    if (sections.length === 0) return;
    middles = sections.map((s) => {
      const r = s.getBoundingClientRect();
      return r.top + scrollY + r.height / 2;
    });
    lastTop = sections.at(-1).getBoundingClientRect().top + scrollY;
  };
  const resize = () => {
    const w = el.clientWidth;
    const h = el.clientHeight;
    if (w === 0 || h === 0) {
      width = 0;
      height = 0;
      return;
    }
    width = w;
    height = h;
    renderer.setPixelRatio(ratio);
    renderer.setSize(width, height, false);
    camera.aspect = width / height;
    camera.updateProjectionMatrix();
    measure();
    if (calmQuery.matches) renderStill();
  };
  /** The section in the middle of the window, as a fraction: 1.5 is halfway from section 1 to section 2. */
  const scrolled = () => {
    if (middles.length === 0) return 0;
    const end = document.documentElement.scrollHeight - innerHeight;
    if (end > 2 && scrollY >= end - 2) return sections.length - 1;
    const y = scrollY + innerHeight / 2;
    if (y <= middles[0]) return 0;
    for (let i = 1; i < middles.length; i++) {
      if (y < middles[i]) return i - 1 + (y - middles[i - 1]) / Math.max(1, middles[i] - middles[i - 1]);
    }
    return middles.length - 1;
  };
  new ResizeObserver(resize).observe(el);
  new ResizeObserver(() => {
    measure();
    if (calmQuery.matches) renderStill();
  }).observe(document.body);
  resize();

  const mouse = new THREE.Vector2();
  const hitPos = new THREE.Vector2();
  const look = new THREE.Vector2();
  const ray = new THREE.Raycaster();
  let turn = 0;
  let turnSpeed = 0;
  let held = null; // the pointer that turns the box
  let lastX = 0;
  addEventListener('pointermove', (e) => {
    if (width === 0 || height === 0) return;
    if (e.pointerType === 'mouse') mouse.set((e.clientX / width) * 2 - 1, 1 - (e.clientY / height) * 2);
    if (e.pointerId !== held) return;
    if (e.pointerType === 'mouse' && !(e.buttons & 1)) return letGo(); // released outside the window
    turnSpeed = (e.clientX - lastX) * 0.012;
    turn += turnSpeed;
    lastX = e.clientX;
    if (calmQuery.matches) renderStill();
  }, { passive: true });
  const letGo = () => {
    held = null;
    document.documentElement.classList.remove('turning');
  };
  addEventListener('pointerdown', (e) => {
    if (held !== null || !e.isPrimary || e.button || width === 0 || height === 0 || e.target?.closest?.('a, button, input, label, #send, dialog')) return;
    hitPos.set((e.clientX / width) * 2 - 1, 1 - (e.clientY / height) * 2);
    if (e.pointerType === 'mouse') mouse.copy(hitPos);
    ray.setFromCamera(hitPos, camera);
    const [hit] = ray.intersectObjects([box, ...floating.map((f) => f.mesh).filter((m) => m.visible)]);
    const sticker = hit && floating.find((f) => f.mesh === hit.object.parent);
    if (sticker) {
      if (!calmQuery.matches) sticker.speed += 14;
    } else if (hit) {
      held = e.pointerId;
      lastX = e.clientX;
      document.documentElement.classList.add('turning');
    }
  });
  for (const type of ['pointerup', 'pointercancel']) addEventListener(type, (e) => e.pointerId === held && letGo());
  addEventListener('blur', letGo);

  // ---- One frame
  const at = new THREE.Vector3();
  function draw(p, dt, t) {
    if (width === 0 || height === 0) return;
    const wide = !tallQuery.matches;
    // The places above are for 1440x900 and 390x844. A narrower window gets a smaller box, closer to the middle; a
    // short phone gets a smaller one, higher up, because the copy takes more of the window.
    const fit = wide ? clamp(width / height / 1.6, 0.7, 1.35) : clamp(height / 800, 0.7, 1);
    const size = wide ? Math.min(1, fit, width / 900) : fit; // the copy next to it doesn't shrink with the window
    sky.material.uniforms.t.value = t;
    sky.material.uniforms.p.value = p;
    sky.material.uniforms.a.value = width / height;
    turnSpeed *= Math.exp(-3.7 * dt);
    if (held === null) turn += turnSpeed * 0.5;

    const hero = 1 - smooth(0.25, 0.5, p); // the send card only drives the box while it is on screen
    packed += clamp(wanted - packed, -dt * 1.6, dt * 0.7);
    gone = calmQuery.matches ? 0 : clamp(gone + dt * (sent && packed >= 1 ? 0.7 : -1.4));
    const filling = smooth(0, 0.4, packed);
    const [x, y, scale, angle] = keyframes(p, wide ? WIDE : TALL);
    const shake = !calmQuery.matches && wanted > 0 && !sent ? Math.sin(t * 40) * 0.012 : 0;
    rig.position.set(wide ? x * fit : x, y + (wide ? 0 : (1 - fit) * 1.9 * (1 - hero)) + hero * gone * gone * 7 + Math.sin(t * 1.1) * 0.03, 0);
    rig.scale.setScalar(scale * size);
    rig.rotation.set(0.05 - look.y * 0.03, angle + turn + look.x * 0.12 + shake * hero, 0);
    set(
      lerp(p < 2 ? 1 - smooth(0.45, 0.85, p) : smooth(2.55, 2.95, p), 1 - smooth(0.35, 0.6, packed), hero),
      lerp(p < 2 ? smooth(0.8, 1.1, p) : 1 - smooth(2.3, 2.6, p), smooth(0.6, 0.98, packed), hero),
    );
    const seal = spring(clamp((p - 0.82) / 0.35)) * (1 - smooth(2.35, 2.6, p));
    lock.visible = seal > 0.01;
    lock.scale.setScalar(0.74 * Math.max(0.001, seal));

    floating.forEach((f, i) => {
      const out = smooth(2.72 + i * 0.03, 3.05 + i * 0.03, p);
      const inside = out > 0 ? 1 - out : smooth(0.12 + i * 0.035, 0.45 + i * 0.035, Math.max(p, hero * filling * 0.75));
      const from = out > 0 ? f.out : f.home;
      at.set(from[0], from[1] + Math.sin(t * 0.9 + i * 1.7) * 0.07, from[2]);
      at.lerp({ x: ((i % 3) - 1) * 0.3, y: 0.45, z: ((i % 2) - 0.5) * 0.4 }, inside);
      at.y += Math.sin(inside * Math.PI) * 0.75; // over the rim, then down
      f.mesh.position.copy(at);
      f.speed *= Math.exp(-2.2 * dt);
      f.spin += f.speed * dt;
      if (f.speed < 0.2) f.spin = damp(f.spin, Math.round(f.spin / (Math.PI * 2)) * Math.PI * 2, 4, dt);
      f.mesh.rotation.set( // always facing the visitor, whatever the box does
        -0.05,
        -rig.rotation.y + f.spin + Math.sin(t * 0.6 + i) * 0.16 + look.x * 0.1,
        f.tilt * 0.5 + Math.sin(t * 0.8 + i * 2) * 0.07 + inside * 2,
      );
      f.mesh.scale.setScalar(f.size * lerp(1, 0.5, inside));
      f.mesh.visible = inside < 0.995;
    });
    falling = falling.filter((f) => {
      f.t += dt * 1.3;
      if (f.t >= 1) {
        rig.remove(f.mesh);
        return false;
      }
      const q = clamp(f.t);
      f.mesh.visible = q > 0;
      f.mesh.position.set(f.x, lerp(3.4, 0.5, q * q), 0);
      f.mesh.rotation.set(0, -rig.rotation.y, q * 2.4);
      f.mesh.scale.setScalar(0.7 * lerp(1.1, 0.6, q));
      return true;
    });
    chips.forEach((chip, i) => {
      const shown = spring(clamp((p - 1.5 - i * 0.06) / 0.4)) * (1 - smooth(2.3 + i * 0.04, 2.55 + i * 0.04, p));
      const [cx, cy] = (wide ? CHIPS_WIDE : CHIPS_TALL)[i];
      chip.visible = shown > 0.01;
      chip.position.set(wide ? cx * fit : cx, (wide ? cy : lerp(2, cy, fit)) + Math.sin(t * 0.9 + i * 1.3) * 0.05, 1);
      chip.scale.setScalar(Math.max(0.001, shown) * (wide ? 1.05 : 0.72) * size);
      chip.rotation.set(-look.y * 0.1, Math.sin(t * 0.7 + i) * 0.14 + look.x * 0.12, i % 2 ? 0.05 : -0.06);
    });

    camera.position.set(look.x * 0.25, 2.5 + look.y * 0.15, 9.8);
    camera.lookAt(0, 0.1, 0);
    if (wide && height > 500) camera.clearViewOffset();
    else {
      // On phones, upright or sideways, the first and last sections are taller than the window. The scene scrolls away with them, so the
      // copy never runs over it.
      const n = sections.length - 1;
      const off =
        Math.min(scrollY, height * 1.2) * (1 - smooth(0.35, 0.85, p)) +
        Math.max(0, scrollY - lastTop) * smooth(n - 0.7, n - 0.2, p);
      camera.setViewOffset(width, height, 0, off, width, height);
    }
    renderer.render(scene, camera);
  }

  let lost = false;
  let hidden = document.hidden;
  let p = scrolled();
  let then = performance.now();
  let t = 0;
  let slow = 0;
  let frames = 0;

  renderStill = () => {
    if (lost || hidden || width === 0 || height === 0) return;
    // Less motion: the box still shows each step, but nothing floats, drifts or eases.
    look.set(0, 0);
    turnSpeed = 0;
    for (const f of floating) {
      f.speed = 0;
      f.spin = 0;
    }
    for (const f of falling) rig.remove(f.mesh);
    falling = [];
    p = scrolled();
    packed = wanted;
    gone = 0;
    draw(p, 0, t);
    if (frames === 0) {
      frames = 1;
      document.documentElement.classList.add('gl');
    }
  };

  const tick = (now) => {
    if (lost || hidden || width === 0 || height === 0) return;
    const real = Math.max(0, (now - then) / 1000);
    const dt = clamp(real, 0, 1 / 20);
    then = now;
    t += dt;
    p = damp(p, scrolled(), 6, dt);
    look.x = damp(look.x, mouse.x, 4, dt);
    look.y = damp(look.y, mouse.y, 4, dt);
    draw(p, dt, t);
    if (frames === 0) document.documentElement.classList.add('gl'); // home.css fades the canvas in
    // Slow device: fewer pixels instead of fewer frames. 30 a second is fine: it is what phones and browsers allow
    // when they save battery. A long gap is a hidden tab, not a slow one.
    slow += real < 0.5 ? real : 0;
    if (++frames % 50 === 0) {
      if (slow / 50 > 1 / 27 && ratio > 1) {
        ratio = Math.max(1, ratio * 0.75);
        resize();
      }
      slow = 0;
    }
  };

  const syncLoop = () => {
    if (lost || hidden) {
      renderer.setAnimationLoop(null);
    } else if (calmQuery.matches) {
      renderer.setAnimationLoop(null);
      renderStill();
    } else {
      then = performance.now();
      slow = 0;
      renderer.setAnimationLoop(tick);
    }
  };

  addEventListener('scroll', () => {
    if (calmQuery.matches) renderStill();
  }, { passive: true });
  calmQuery.addEventListener('change', syncLoop);
  document.addEventListener('visibilitychange', () => {
    hidden = document.hidden;
    if (hidden) letGo();
    syncLoop();
  });
  el.addEventListener('webglcontextlost', (e) => {
    e.preventDefault();
    lost = true;
    letGo();
    document.documentElement.classList.remove('gl');
    document.documentElement.classList.add('no-gl');
    syncLoop();
  });
  el.addEventListener('webglcontextrestored', () => {
    lost = false;
    document.documentElement.classList.remove('no-gl');
    // Objects from the lost context are already gone; drop references without deleting them on the new context.
    key.shadow.map = null;
    envRT = null;
    buildEnv();
    frames = 0;
    resize();
    syncLoop();
  });

  syncLoop();
}
