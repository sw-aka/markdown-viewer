// GeoJSON / TopoJSON code blocks render as an interactive map, like GitHub.
import L from 'leaflet';
import { feature } from 'topojson-client';

// Far beyond any real longitude or projected coordinate. Past 2^53 pixels
// Leaflet's tile loop (i++ on a float) never ends and freezes the page.
const MAX_COORDINATE = 1e8;
// Points a TopoJSON file may expand to: a small file can use one long arc
// thousands of times.
const MAX_POSITIONS = 1_000_000;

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
const isPosition = (value) => Array.isArray(value) && value.length <= 16
  && value.every((n, i) => (i < 2 ? typeof n === 'number' : typeof n !== 'object' || n === null));
const isLine = (value) => Array.isArray(value) && value.every(isPosition);

export function checkTopoJSON(topology) {
  if (topology.arcs != null && !(Array.isArray(topology.arcs) && topology.arcs.every(isLine))) {
    throw new Error('Invalid arcs');
  }
  let positions = 0;
  const count = (arcs) => {
    // topojson-client also reads an object with a length as a list.
    if (!Array.isArray(arcs) && typeof arcs !== 'number') throw new Error('Invalid arcs');
    if (Array.isArray(arcs)) arcs.forEach(count);
    else positions += topology.arcs?.[arcs < 0 ? ~arcs : arcs]?.length ?? 0;
    if (positions > MAX_POSITIONS) throw new Error('Too many coordinates');
  };
  const visit = (object) => {
    const coordinates = object?.coordinates;
    if (coordinates != null && !isPosition(coordinates) && !isLine(coordinates)) throw new Error('Invalid coordinates');
    if (object?.arcs) count(object.arcs);
    if (Array.isArray(object?.geometries)) object.geometries.forEach(visit);
  };
  Object.values(topology.objects ?? {}).forEach(visit);
}

export function renderMap(el, source, kind, dark) {
  let data = JSON.parse(source);
  if (kind === 'topojson') {
    checkTopoJSON(data);
    const objects = Object.values(data.objects ?? {});
    if (!objects.length) throw new Error('TopoJSON has no objects');
    data = {
      type: 'FeatureCollection',
      features: objects.flatMap((object) => {
        const f = feature(data, object);
        return f.type === 'FeatureCollection' ? f.features : [f];
      }),
    };
  }

  checkGeoJSON(data);

  const container = document.createElement('div');
  container.className = 'mdv-map';
  el.replaceChildren(container);

  const map = L.map(container, { scrollWheelZoom: false, attributionControl: true });
  try {
    addLayers(map, data, dark);
  } catch (error) {
    // The caller shows the error in place of the map.
    map.remove();
    throw error;
  }
  // The container may have been laid out after creation.
  requestAnimationFrame(() => map.invalidateSize());
  return () => map.remove();
}

function addLayers(map, data, dark) {
  // Esri basemaps need no API key; pick the light or dark canvas to match.
  const service = dark ? 'Canvas/World_Dark_Gray_Base' : 'World_Street_Map';
  L.tileLayer(`https://server.arcgisonline.com/ArcGIS/rest/services/${service}/MapServer/tile/{z}/{y}/{x}`, {
    maxZoom: dark ? 16 : 19,
    attribution: 'Tiles &copy; Esri',
  }).addTo(map);

  const color = dark ? '#4493f8' : '#0969da';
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
          td.textContent = typeof v === 'object' ? JSON.stringify(v) : String(v);
          tr.append(th, td);
          return tr;
        });
        const table = document.createElement('table');
        table.append(...rows);
        l.bindPopup(table);
      }
    },
  }).addTo(map);

  const bounds = layer.getBounds();
  if (bounds.isValid()) map.fitBounds(bounds, { padding: [24, 24], maxZoom: 14 });
  else map.setView([0, 0], 1);
}
