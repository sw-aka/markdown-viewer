// GeoJSON / TopoJSON code blocks render as an interactive map, like GitHub.
import L from 'leaflet';
import { feature } from 'topojson-client';

// Far beyond any real longitude or projected coordinate. Past 2^53 pixels
// Leaflet's tile loop (i++ on a float) never ends and freezes the page.
const MAX_COORDINATE = 1e8;
// Points a TopoJSON file may expand to: a small file can use one long arc
// thousands of times.
const MAX_POSITIONS = 1_000_000;
// With more shapes than this, none of them is a stop for Tab: nobody can step
// through thousands of points to reach the text below the map.
const MAX_STOPS = 100;

function checkCoordinates(value) {
  if (!Array.isArray(value)) throw new Error('Invalid coordinates');
  if (value.some(Array.isArray)) {
    value.forEach(checkCoordinates);
    return;
  }
  // Only longitude and latitude are drawn. Altitude, time and the like may
  // follow and may have any value.
  if (!value.length) return;
  for (const number of [value[0], value[1]]) {
    if (typeof number !== 'number' || !(Math.abs(number) <= MAX_COORDINATE)) throw new Error('Invalid coordinates');
  }
}

export function checkGeoJSON(node) {
  if (!node || typeof node !== 'object') return;
  // Leaflet also draws a plain list.
  if (Array.isArray(node)) {
    node.forEach(checkGeoJSON);
    return;
  }
  if (node.coordinates != null) checkCoordinates(node.coordinates);
  if (node.geometry) checkGeoJSON(node.geometry);
  for (const child of [node.features, node.geometries]) {
    // Leaflet would also walk through anything else with a length.
    if (child != null && !Array.isArray(child)) throw new Error('Invalid list');
    child?.forEach(checkGeoJSON);
  }
}

// topojson-client goes through every number of a position, or as many as an
// object claims to have. It adds up the first two: text would get longer and longer.
const isPosition = (value) => Array.isArray(value) && value.length >= 2 && value.length <= 16
  && value.every((n, i) => (i < 2 ? typeof n === 'number' : typeof n !== 'object' || n === null));

/**
 * The features of a topology. topojson-client reads only what is complete and
 * stops at anything else, so what is broken is left out before: a line with a
 * missing arc, a polygon without its outer ring, a hole, a point, an object.
 * With nothing left to draw, the first problem is the error.
 */
export function readTopoJSON(topology) {
  if (!topology || typeof topology !== 'object') throw new Error('TopoJSON has no objects');
  const { transform = null, arcs = null, objects } = topology;
  // Without a transform the numbers are coordinates. With a broken one nobody
  // knows where anything is.
  const numbers = transform === null ? [1, 1, 0, 0]
    : [transform.scale?.[0], transform.scale?.[1], transform.translate?.[0], transform.translate?.[1]];
  if (!numbers.every(Number.isFinite)) throw new Error('Invalid transform');
  const [kx, ky, dx, dy] = numbers;
  const isOnMap = (x, y) => Math.abs(x * kx + dx) <= MAX_COORDINATE && Math.abs(y * ky + dy) <= MAX_COORDINATE;

  let problem = null;
  const reject = (message) => {
    problem ??= message;
    return null;
  };
  // With a transform, each position of an arc continues from the one before.
  const isArc = (arc) => {
    let x = 0;
    let y = 0;
    return Array.isArray(arc) && arc.length > 0 && arc.every((position) => {
      if (!isPosition(position)) return false;
      [x, y] = transform === null ? position : [x + position[0], y + position[1]];
      return isOnMap(x, y);
    });
  };
  const goodArcs = Array.isArray(arcs) ? arcs.map(isArc) : [];
  let positions = 0;

  const point = (position) => (isPosition(position) && isOnMap(position[0], position[1]) ? position : reject('Invalid coordinates'));
  const line = (indexes) => {
    if (!Array.isArray(indexes) || !indexes.length) return reject('Invalid arcs');
    // ~index is the arc read backwards.
    if (!indexes.every((index) => Number.isInteger(index) && goodArcs[index < 0 ? ~index : index])) return reject('Invalid arcs');
    for (const index of indexes) positions += arcs[index < 0 ? ~index : index].length;
    if (positions > MAX_POSITIONS) throw new Error('Too many coordinates');
    return indexes;
  };
  const list = (values, read, message) => {
    if (!Array.isArray(values)) return reject(message);
    const good = values.map(read).filter((value) => value !== null);
    return good.length ? good : reject('TopoJSON has nothing to draw');
  };
  const polygon = (rings) => {
    if (!Array.isArray(rings) || !rings.length) return reject('Invalid arcs');
    const outer = line(rings[0]);
    return outer && [outer, ...rings.slice(1).map(line).filter((ring) => ring !== null)];
  };
  const geometry = (object) => {
    if (!object || typeof object !== 'object') return reject('Invalid object');
    const keep = (name, value) => value && { ...object, [name]: value };
    switch (object.type) {
      case 'GeometryCollection': return keep('geometries', list(object.geometries, geometry, 'Invalid object'));
      case 'Point': return keep('coordinates', point(object.coordinates));
      case 'MultiPoint': return keep('coordinates', list(object.coordinates, point, 'Invalid coordinates'));
      case 'LineString': return keep('arcs', line(object.arcs));
      case 'MultiLineString': return keep('arcs', list(object.arcs, line, 'Invalid arcs'));
      case 'Polygon': return keep('arcs', polygon(object.arcs));
      case 'MultiPolygon': return keep('arcs', list(object.arcs, polygon, 'Invalid arcs'));
      default: return reject('TopoJSON has nothing to draw'); // Unknown, or null: a shape without a place.
    }
  };
  const good = Object.values(objects ?? {}).map(geometry).filter((object) => object !== null);
  if (!good.length) throw new Error(problem ?? 'TopoJSON has no objects');
  return good.flatMap((object) => {
    const f = feature({ transform, arcs }, object);
    return f.type === 'FeatureCollection' ? f.features : [f];
  });
}

/** With `still`, the map is only looked at once, on paper: nothing moves or fades in. */
export function renderMap(el, source, kind, dark, still = false) {
  let data = JSON.parse(source);
  if (kind === 'topojson') data = { type: 'FeatureCollection', features: readTopoJSON(data) };
  checkGeoJSON(data);

  const container = document.createElement('div');
  container.className = 'mdv-map';
  el.replaceChildren(container);

  container.setAttribute('role', 'group');
  container.setAttribute('aria-label', 'Map');
  const animated = !still && !window.matchMedia?.('(prefers-reduced-motion: reduce)').matches;
  const map = L.map(container, {
    scrollWheelZoom: false, zoomControl: !still, attributionControl: true,
    zoomAnimation: animated, fadeAnimation: animated, markerZoomAnimation: animated, inertia: animated,
  });
  let fit;
  try {
    fit = addLayers(map, data, dark);
  } catch (error) {
    // The caller shows the error in place of the map.
    map.remove();
    throw error;
  }
  if (still) {
    // The tiles were chosen for this width, and the page can get wider still.
    container.style.width = `${container.offsetWidth}px`;
    return () => map.remove();
  }
  // Fits the map again when it gets another size, or its first one on opening
  // the <details> around it. Not after the reader has moved it.
  let size = map.getSize();
  let isMoved = false;
  map.on('movestart', () => { isMoved = true; });
  const resize = new ResizeObserver(() => {
    map.invalidateSize({ pan: false });
    const now = map.getSize();
    if (isMoved || !now.x || !now.y || now.equals(size)) return;
    size = now;
    fit();
    isMoved = false; // That was not the reader.
  });
  resize.observe(container);
  return () => {
    resize.disconnect();
    map.remove();
  };
}

// Text of a property, which can be anything that JSON can hold. String() and
// join() call toString, and a document can put something else there.
function propertyText(value) {
  try {
    return typeof value === 'object' ? JSON.stringify(value) : String(value);
  } catch {
    return '…'; // Nested too deeply.
  }
}

function shapeName(properties) {
  const [first] = Object.entries(properties);
  const name = properties.name ?? properties.title ?? `${first[0]}: ${propertyText(first[1])}`;
  return (typeof name === 'object' ? '' : String(name).trim().slice(0, 100)) || 'Map feature';
}

// MultiPoint and GeometryCollection are groups: every part of them is a stop for
// Tab, but the popup belongs to the group. Shapes without a point have no place.
const partsOf = (layer) => (layer.getLayers ? layer.getLayers().flatMap(partsOf)
  : [layer].filter((part) => part.getElement?.() && (part.getLatLng || part.getBounds().isValid())));

function placeOf(part) {
  if (part.getLatLng) return part.getLatLng();
  try {
    return part.getCenter();
  } catch {
    return part.getBounds().getCenter(); // Its first line or ring is empty.
  }
}

// Leaflet draws shapes as SVG paths that only a mouse can reach.
function addKeyboardPopup(shape, parts, label) {
  // The path whose key opened the popup.
  let opener = null;
  for (const part of parts) {
    const path = part.getElement();
    path.setAttribute('tabindex', '0');
    path.setAttribute('role', 'button');
    path.setAttribute('aria-label', label);
    path.addEventListener('keydown', (event) => {
      if (event.key !== 'Enter' && event.key !== ' ') return;
      event.preventDefault();
      event.stopPropagation();
      shape.openPopup(placeOf(part));
      const popup = shape.getPopup().getElement();
      if (!popup) return;
      opener = path;
      popup.tabIndex = -1;
      popup.focus({ preventScroll: true });
    });
  }
  shape.on('popupclose', ({ popup }) => {
    // Not when the reader has already moved on to something else.
    const active = document.activeElement;
    if (popup.getElement()?.contains(active) || active === document.body) opener?.focus({ preventScroll: true });
    opener = null;
  });
}

// Leaflet itself does this only while the map has the focus, not its popup.
function closePopupWithEscape(map) {
  map.getContainer().addEventListener('keydown', (event) => {
    if (event.key !== 'Escape') return;
    map.eachLayer((layer) => {
      if (!(layer instanceof L.Popup)) return;
      event.preventDefault();
      event.stopPropagation();
      map.closePopup(layer);
    });
  });
}

function addLayers(map, data, dark) {
  // Esri basemaps need no API key; pick the light or dark canvas to match.
  const service = dark ? 'Canvas/World_Dark_Gray_Base' : 'World_Street_Map';
  L.tileLayer(`https://server.arcgisonline.com/ArcGIS/rest/services/${service}/MapServer/tile/{z}/{y}/{x}`, {
    maxZoom: dark ? 16 : 19,
    attribution: 'Tiles &copy; Esri',
  }).addTo(map);

  const color = dark ? '#4493f8' : '#0969da';
  const described = [];
  const layer = L.geoJSON(data, {
    style: () => ({ color, weight: 2, fillOpacity: 0.2 }),
    pointToLayer: (_feature, latlng) => L.circleMarker(latlng, { radius: 6, color, weight: 2, fillOpacity: 0.6 }),
    onEachFeature: (f, l) => {
      const props = f.properties && Object.entries(f.properties);
      if (props?.length) {
        const rows = props.map(([k, v]) => {
          const tr = document.createElement('tr');
          const th = document.createElement('th');
          const td = document.createElement('td');
          th.textContent = k;
          td.textContent = propertyText(v);
          tr.append(th, td);
          return tr;
        });
        const table = document.createElement('table');
        table.append(...rows);
        l.bindPopup(table);
        described.push([l, shapeName(f.properties)]);
      }
    },
  }).addTo(map);

  const bounds = layer.getBounds();
  const fit = () => {
    if (bounds.isValid()) map.fitBounds(bounds, { padding: [24, 24], maxZoom: 14, animate: false });
    else map.setView([0, 0], 1, { animate: false });
  };
  fit();
  // Only now do the shapes have elements.
  const stops = described.map(([shape, label]) => [shape, partsOf(shape), label]);
  if (stops.reduce((sum, [, parts]) => sum + parts.length, 0) <= MAX_STOPS) {
    for (const stop of stops) addKeyboardPopup(...stop);
  }
  closePopupWithEscape(map);
  return fit;
}
