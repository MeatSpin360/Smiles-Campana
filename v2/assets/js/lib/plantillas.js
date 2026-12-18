// Plantillas de documentos: un formato de texto simple, campos que se completan solos y la impresión.
//
// Formato (una línea por renglón; los párrafos se separan con una línea en blanco):
//   # Título              ## Subtítulo
//   1. Cláusula numerada  (todas con "1."; se numeran solas)
//   - Viñeta              (con dos espacios adelante queda dentro de la cláusula anterior)
//   **negrita**           ____ (tres o más guiones bajos) línea para completar a mano
//   {{campo}}             se completa al generar el documento; vacío, queda una línea para completar a mano
//   {{#menor}}...{{/menor}}  parte opcional: al generar aparece un interruptor ("Es menor de edad"); si está
//                         apagado, ese texto (y sus campos) no va. Sirve con cualquier nombre: {{#garantia}}...{{/garantia}}
import { CONSULTORIO } from '../../../config.js';

/** Campos que se completan solos (con los datos del paciente y del consultorio). */
export const CAMPOS_AUTO = [
  { id: 'paciente', texto: 'Nombre del paciente' },
  { id: 'dni', texto: 'DNI del paciente' },
  { id: 'domicilio', texto: 'Domicilio del paciente' },
  { id: 'responsable', texto: 'Responsable (si es menor)' },
  { id: 'responsable_dni', texto: 'DNI del responsable' },
  { id: 'fecha', texto: 'Fecha' },
  { id: 'profesional', texto: 'Profesional' },
  { id: 'matricula', texto: 'Matrícula' },
  { id: 'consultorio', texto: 'Domicilio del consultorio' },
];
const AUTO = new Set(CAMPOS_AUTO.map((c) => c.id));
const PATRON = /\{\{\s*([a-z0-9_áéíóúñ]+)\s*\}\}/gi;
const BLOQUE = /\{\{#\s*([a-z0-9_áéíóúñ]+)\s*\}\}([\s\S]*?)\{\{\/\s*\1\s*\}\}/gi;

/** Partes opcionales de la plantilla ({{#id}}...{{/id}}), en orden. */
export function bloquesDe(contenido) {
  const ids = [];
  for (const [, id] of String(contenido || '').matchAll(BLOQUE)) if (!ids.includes(id.toLowerCase())) ids.push(id.toLowerCase());
  return ids;
}
/** Texto del interruptor de una parte opcional. */
export const etiquetaBloque = (id) => (id === 'menor' ? 'Es menor de edad (incluye al responsable)' : `Incluir: ${etiquetaCampo(id).toLowerCase()}`);
/** Deja las partes opcionales encendidas (sin sus marcas) y quita las apagadas. */
export function aplicarBloques(contenido, activos) {
  return String(contenido || '').replace(BLOQUE, (_, id, dentro) => (activos.has(id.toLowerCase()) ? dentro : ''));
}

const fmtFecha = new Intl.DateTimeFormat('es-AR', { day: 'numeric', month: 'long', year: 'numeric', timeZone: 'America/Argentina/Buenos_Aires' });
export const fechaDocumento = (d = new Date()) => fmtFecha.format(d);

/** Nombre legible de un campo propio de la plantilla: "controles_mensuales" → "Controles mensuales". */
export const etiquetaCampo = (id) => CAMPOS_AUTO.find((c) => c.id === id)?.texto
  || (id.replace(/_/g, ' ').replace(/^./, (c) => c.toUpperCase()));

/** Campos de la plantilla que no se completan solos (hay que pedirlos al generar). */
export function camposPropios(contenido) {
  const vistos = [];
  for (const [, id] of String(contenido || '').matchAll(PATRON)) {
    const k = id.toLowerCase();
    if (!AUTO.has(k) && !vistos.includes(k)) vistos.push(k);
  }
  return vistos;
}

/**
 * Plantilla general (folleto informativo): no tiene datos para completar ni partes opcionales.
 * Se imprime tal cual desde la pestaña Documentos y no se ofrece en la ficha del paciente.
 */
export const esGeneral = (contenido) => !/\{\{\s*[#/]?\s*[a-z0-9_áéíóúñ]+\s*\}\}/i.test(String(contenido || ''));

/**
 * Texto para imprimir "en blanco": con las partes opcionales incluidas y los datos del paciente como líneas
 * para completar a mano. Los del consultorio (profesional, matrícula, domicilio) sí se completan.
 */
export function enBlanco(contenido) {
  const c = String(contenido || '');
  return rellenar(aplicarBloques(c, new Set(bloquesDe(c))), {
    profesional: CONSULTORIO.profesional || '',
    matricula: CONSULTORIO.matricula || '',
    consultorio: CONSULTORIO.direccion || '',
  });
}

/** Valores automáticos para un paciente. */
export function valoresAuto(p, fecha = new Date()) {
  return {
    paciente: [p.nombre, p.apellido].filter(Boolean).join(' '),
    dni: p.dni || '',
    domicilio: p.direccion || '',
    responsable: p.responsable_nombre || '',
    responsable_dni: p.responsable_dni || '',
    fecha: fechaDocumento(fecha),
    profesional: CONSULTORIO.profesional || '',
    matricula: CONSULTORIO.matricula || '',
    consultorio: CONSULTORIO.direccion || '',
  };
}

/** Reemplaza los campos. Los vacíos quedan como una línea para completar a mano. */
export function rellenar(contenido, valores) {
  return String(contenido || '').replace(PATRON, (_, id) => {
    const v = String(valores[id.toLowerCase()] ?? '').trim().replace(/\s+/g, ' ');
    return v || '____________________';
  });
}

const esc = (s) => String(s ?? '').replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));

function enLinea(texto) {
  // Un renglón que es solo una línea (por ejemplo, para escribir la medicación) ocupa todo el ancho
  if (/^_{3,}$/.test(String(texto).trim())) return '<span class="linea linea-completa"></span>';
  return esc(texto)
    .replace(/\*\*(.+?)\*\*/g, '<strong>$1</strong>')
    .replace(/_{3,}/g, (m) => `<span class="linea" style="min-width:${Math.min(m.length * 0.45, 14)}em"></span>`)
    // Marcas de una parte opcional (en la vista previa de la plantilla)
    .replace(/\{\{#\s*([a-z0-9_áéíóúñ]+)\s*\}\}/gi, (_, id) => `<span class="marca-opcional">si ${esc(etiquetaBloque(id.toLowerCase()).toLowerCase())}:</span>`)
    .replace(/\{\{\/\s*([a-z0-9_áéíóúñ]+)\s*\}\}/gi, '<span class="marca-opcional">fin</span>')
    // Un campo sin completar todavía (en la vista previa de la plantilla)
    .replace(/\{\{\s*([a-z0-9_áéíóúñ]+)\s*\}\}/gi, (_, id) => `<span class="campo-plantilla">${esc(etiquetaCampo(id.toLowerCase()))}</span>`);
}

/** Convierte el texto de una plantilla (o de un documento ya completado) a HTML. */
export function aHtml(texto) {
  const lineas = String(texto || '').replace(/\r/g, '').split('\n');
  const out = [];
  let parrafo = [];
  let lista = null; // { items: [{ texto, sub: [] }] } numerada
  let vinetas = null;
  // Un párrafo donde todos los renglones terminan en una línea (firma, aclaración, DNI...) va más espaciado
  const cerrarParrafo = () => {
    if (!parrafo.length) return;
    const renglones = parrafo.every((l) => /_{3,}\s*$/.test(l));
    out.push(`<p${renglones ? ' class="renglones"' : ''}>${parrafo.map(enLinea).join('<br>')}</p>`);
    parrafo = [];
  };
  const cerrarVinetas = () => { if (vinetas) { out.push(`<ul>${vinetas.map((v) => `<li>${enLinea(v)}</li>`).join('')}</ul>`); vinetas = null; } };
  const cerrarLista = () => {
    if (lista) {
      out.push(`<ol>${lista.map((i) => `<li>${enLinea(i.texto)}${i.sub.length ? `<ul>${i.sub.map((v) => `<li>${enLinea(v)}</li>`).join('')}</ul>` : ''}</li>`).join('')}</ol>`);
      lista = null;
    }
  };
  const cerrarTodo = () => { cerrarParrafo(); cerrarVinetas(); cerrarLista(); };
  for (const cruda of lineas) {
    const l = cruda.trimEnd();
    let m;
    if (!l.trim()) { cerrarParrafo(); cerrarVinetas(); continue; }
    if ((m = l.match(/^(#{1,2})\s+(.*)$/))) { cerrarTodo(); out.push(`<h${m[1].length}>${enLinea(m[2])}</h${m[1].length}>`); continue; }
    if ((m = l.match(/^\d+[.)]\s+(.*)$/))) { cerrarParrafo(); cerrarVinetas(); (lista ??= []).push({ texto: m[1], sub: [] }); continue; }
    if ((m = l.match(/^(\s+)[-•]\s+(.*)$/)) && lista) { lista.at(-1).sub.push(m[2]); continue; }
    if ((m = l.match(/^\s*[-•]\s+(.*)$/))) { cerrarParrafo(); cerrarLista(); (vinetas ??= []).push(m[1]); continue; }
    cerrarVinetas(); cerrarLista();
    parrafo.push(l.trim());
  }
  cerrarTodo();
  return out.join('\n');
}

/** Estilos del documento (vista previa en pantalla e impresión). */
export const ESTILOS_DOCUMENTO = `
  .doc { font-family: 'Segoe UI', Roboto, Helvetica, Arial, sans-serif; color: #262140; font-size: 10.5pt; line-height: 1.5; }
  .doc h1 { font-size: 15pt; text-align: center; margin: 14px 0 14px; letter-spacing: 0.02em; }
  .doc h2 { font-size: 12pt; margin: 14px 0 6px; }
  .doc p { margin: 0 0 10px; text-align: justify; }
  .doc ol { margin: 0 0 12px; padding-left: 1.6em; }
  .doc ol > li { margin-bottom: 6px; text-align: justify; padding-left: 0.2em; }
  .doc ul { margin: 4px 0 8px; padding-left: 1.4em; }
  .doc .linea { display: inline-block; border-bottom: 1px solid #262140; height: 1em; vertical-align: baseline; }
  .doc .marca-opcional { background: #fbf1cf; color: #6b5308; border-radius: 4px; padding: 0 4px; font-size: 0.8em; font-weight: 600; }
  .doc .campo-plantilla { background: #e8e7f5; color: #4b4796; border-radius: 4px; padding: 0 4px; font-size: 0.9em; }
  .doc p.renglones { text-align: left; margin-top: 22px; line-height: 2.4; break-inside: avoid; }
  .doc .linea-completa { display: block; width: 100%; height: 1.5em; }
  .doc h1, .doc h2 { break-after: avoid; }
`;

/** Imprime (o guarda como PDF) un documento ya completado, con el encabezado del consultorio. */
export function imprimirDocumento({ titulo, contenido, paciente }) {
  const base = new URL('.', location.href).href;
  const html = `<!doctype html><html lang="es"><head><meta charset="utf-8"><base href="${esc(base)}">
<title>${esc(`${titulo}${paciente ? ` - ${paciente}` : ''}`)}</title>
<style>
  @page { size: A4; margin: 16mm 18mm 18mm; }
  body { margin: 0; }
  header { display: flex; justify-content: space-between; align-items: flex-start; gap: 16px; border-bottom: 2px solid #8d8ac6; padding-bottom: 10px;
    font-family: 'Segoe UI', Roboto, Helvetica, Arial, sans-serif; }
  header img { height: 54px; }
  .consultorio { text-align: right; font-size: 9pt; color: #5d5875; line-height: 1.4; }
  .consultorio strong { color: #262140; font-size: 10.5pt; }
  .doc p:last-child { margin-bottom: 0; }
  ${ESTILOS_DOCUMENTO}
</style></head><body>
<header>
  <img src="assets/img/logo.png" alt="${esc(CONSULTORIO.nombre)}">
  <div class="consultorio"><strong>${esc(CONSULTORIO.profesional)}</strong><br>${esc(CONSULTORIO.especialidad || '')}${CONSULTORIO.matricula ? ` · ${esc(CONSULTORIO.matricula)}` : ''}<br>
  ${esc(CONSULTORIO.direccion)}<br>Tel. ${esc(CONSULTORIO.telefono)} · ${esc(CONSULTORIO.email)}</div>
</header>
<div class="doc">${aHtml(contenido)}</div>
</body></html>`;
  const marco = document.createElement('iframe');
  marco.className = 'marco-impresion';
  marco.title = 'Impresión del documento';
  marco.setAttribute('aria-hidden', 'true');
  document.body.append(marco);
  marco.contentDocument.open();
  marco.contentDocument.write(html);
  marco.contentDocument.close();
  const imprimir = () => { marco.contentWindow.focus(); marco.contentWindow.print(); setTimeout(() => marco.remove(), 60_000); };
  const logo = marco.contentDocument.querySelector('img');
  if (logo.complete) setTimeout(imprimir, 50);
  else { logo.addEventListener('load', imprimir, { once: true }); logo.addEventListener('error', imprimir, { once: true }); }
}
