// STL code blocks (ASCII STL) render as an interactive 3D viewer, like GitHub.
import * as THREE from 'three';
import { OrbitControls } from 'three/examples/jsm/controls/OrbitControls.js';

// Vertex positions of an ASCII STL model. Not three's STLLoader: its patterns
// take quadratic time on unclosed "solid" or "facet" lines, and it reads text
// that does not start with "solid" as a binary file of any claimed size.
export function parseSTL(source) {
  if (!/^\s*solid/.test(source)) throw new Error('Not an ASCII STL model');
  const positions = [];
  for (const solid of source.split('endsolid')) {
    // The name comes before the first facet and may contain anything.
    const start = solid.indexOf('facet');
    if (start < 0) continue;
    for (const [, ...numbers] of solid.slice(start).matchAll(/vertex\s+(\S+)\s+(\S+)\s+(\S+)/g)) {
      for (const text of numbers) {
        const number = Math.fround(Number(text));
        if (!Number.isFinite(number)) throw new Error(`Invalid number: ${text.slice(0, 40)}`);
        positions.push(number);
      }
    }
  }
  if (!positions.length || positions.length % 9) throw new Error('The model has no complete triangles');
  return new Float32Array(positions);
}

// WebKit takes the picture away from the oldest of more than 16 WebGL canvases.
// So one hidden canvas draws every model, and each block shows a copy.
let shared = null;
const views = new Set(); // For each model, how to draw it and to offer a reload.
let hasRebuilt = false;

function openRenderer() {
  if (shared) return shared;
  const renderer = new THREE.WebGLRenderer({ antialias: true, alpha: true });
  // After a pause of the graphics chip. three.js itself has asked for this.
  renderer.domElement.addEventListener('webglcontextrestored', drawAll);
  // It may never come back, for example after a crash of the graphics process.
  // The page starts over by itself once: a model could be what crashes it.
  renderer.domElement.addEventListener('webglcontextlost', () => setTimeout(() => {
    if (shared !== renderer || !renderer.getContext().isContextLost()) return;
    if (hasRebuilt) offerReload();
    else rebuild();
  }, 1000));
  shared = renderer;
  return shared;
}

function drawAll() {
  for (const view of views) {
    view.offer(false);
    view.draw();
  }
}

function offerReload() {
  for (const view of views) view.offer(true);
}

function rebuild() {
  hasRebuilt = true;
  shared?.dispose();
  shared = null;
  try {
    openRenderer();
  } catch {
    offerReload();
    return;
  }
  drawAll();
}

function closeRenderer() {
  if (views.size || !shared) return;
  shared.dispose();
  shared.forceContextLoss();
  shared = null;
}

// Draws into the shared canvas, which can only be read right afterwards.
function paint(scene, camera, width, height, ratio) {
  const renderer = openRenderer();
  if (renderer.getPixelRatio() !== ratio) renderer.setPixelRatio(ratio);
  const size = renderer.getSize(new THREE.Vector2());
  if (size.x !== width || size.y !== height) renderer.setSize(width, height, false);
  renderer.render(scene, camera);
  return renderer.domElement;
}

/** With `still`, the model becomes a picture: a canvas can print empty. */
export function renderSTL(el, source, dark, still = false) {
  const geometry = new THREE.BufferGeometry();
  geometry.setAttribute('position', new THREE.BufferAttribute(parseSTL(source), 3));
  geometry.computeVertexNormals();
  geometry.center();
  geometry.computeBoundingSphere();
  const radius = geometry.boundingSphere?.radius || 1;

  const container = document.createElement('div');
  container.className = 'mdv-stl';
  el.replaceChildren(container);

  const width = container.clientWidth || 600;
  const height = container.clientHeight || 420;
  openRenderer(); // An error is shown in place of the model.
  const canvas = document.createElement('canvas');
  container.appendChild(canvas);
  canvas.tabIndex = 0;
  // Not role="img": VoiceOver would keep the arrow keys for itself.
  canvas.setAttribute('role', 'application');
  canvas.setAttribute('aria-roledescription', '3D model');
  canvas.setAttribute('aria-label', '3D model. Arrow keys rotate it, plus and minus zoom, zero resets it.');

  const scene = new THREE.Scene();
  const camera = new THREE.PerspectiveCamera(45, width / height, radius / 100, radius * 100);
  camera.position.set(radius * 1.6, radius * 1.2, radius * 2.2);
  camera.lookAt(0, 0, 0);

  scene.add(new THREE.AmbientLight(0xffffff, dark ? 0.6 : 0.8));
  const light = new THREE.DirectionalLight(0xffffff, 1.6);
  light.position.set(1, 2, 3);
  scene.add(light);
  const back = new THREE.DirectionalLight(0xffffff, 0.6);
  back.position.set(-2, -1, -2);
  scene.add(back);

  const material = new THREE.MeshPhongMaterial({ color: dark ? 0x4493f8 : 0x0969da, specular: 0x222222, shininess: 40 });
  scene.add(new THREE.Mesh(geometry, material));

  if (still) {
    const picture = document.createElement('img');
    picture.alt = '3D model';
    picture.src = paint(scene, camera, width, height, 2).toDataURL('image/png');
    container.replaceChildren(picture);
    geometry.dispose();
    material.dispose();
    closeRenderer();
    return undefined;
  }

  const controls = new OrbitControls(camera, canvas);
  controls.enableZoom = true;

  // Drawn on demand instead of in a loop, and only near the window: a canvas
  // takes several megabytes.
  let size = { width, height };
  const { top, bottom } = container.getBoundingClientRect();
  let isNear = bottom > -window.innerHeight && top < 2 * window.innerHeight;
  const draw = () => {
    // Without the graphics chip the last picture stays.
    if (!isNear || !shared || shared.getContext().isContextLost()) return;
    const ratio = window.devicePixelRatio;
    const picture = paint(scene, camera, size.width, size.height, ratio);
    canvas.width = picture.width;
    canvas.height = picture.height;
    canvas.getContext('2d').drawImage(picture, 0, 0);
  };
  const near = new IntersectionObserver((entries) => {
    isNear = entries.at(-1).isIntersecting;
    if (isNear) draw();
    else canvas.width = canvas.height = 0;
  }, { rootMargin: '100%' });
  near.observe(container);
  const reload = document.createElement('button');
  reload.type = 'button';
  reload.className = 'mdv-stl-reload';
  reload.textContent = 'Reload model';
  reload.addEventListener('click', () => {
    canvas.focus();
    rebuild();
  });
  const offer = (isLost) => (isLost ? container.append(reload) : reload.remove());
  const view = { draw, offer };
  views.add(view);
  offer(hasRebuilt && openRenderer().getContext().isContextLost());
  controls.addEventListener('change', draw);
  draw();

  // OrbitControls redraws through its change event.
  const step = Math.PI / 12;
  const keys = {
    ArrowLeft: () => controls.rotateLeft(step),
    ArrowRight: () => controls.rotateLeft(-step),
    ArrowUp: () => controls.rotateUp(step),
    ArrowDown: () => controls.rotateUp(-step),
    '+': () => controls.dollyIn(0.8),
    '=': () => controls.dollyIn(0.8),
    '-': () => controls.dollyOut(0.8),
    0: () => controls.reset(),
  };
  canvas.addEventListener('keydown', (event) => {
    if (event.metaKey || event.ctrlKey || event.altKey || !Object.hasOwn(keys, event.key)) return;
    event.preventDefault();
    keys[event.key]();
  });

  const resize = new ResizeObserver(() => {
    const w = container.clientWidth;
    const h = container.clientHeight;
    if (!w || !h) return;
    size = { width: w, height: h };
    camera.aspect = w / h;
    camera.updateProjectionMatrix();
    draw();
  });
  resize.observe(container);

  // Returned to main.js, which calls it when the block goes away.
  return () => {
    resize.disconnect();
    near.disconnect();
    views.delete(view);
    controls.dispose();
    geometry.dispose();
    material.dispose();
    closeRenderer();
  };
}
