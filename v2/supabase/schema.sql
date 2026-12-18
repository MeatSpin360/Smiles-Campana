-- =====================================================================
-- Smiles Campana: esquema de base de datos para Supabase
-- Pegar completo en Supabase > SQL Editor > New query > Run.
-- Se puede volver a ejecutar sin perder datos (usa "if not exists").
-- =====================================================================

-- ---------- Tipos ----------
do $$ begin
  create type rol as enum ('paciente', 'recepcion', 'odontologia', 'admin');
exception when duplicate_object then null; end $$;
-- Contabilidad: lista de precios y pagos. No ve agenda, fichas ni historia clínica.
-- (Se compara como texto en las reglas para que el valor nuevo se pueda usar en la misma ejecución.)
alter type rol add value if not exists 'contabilidad';

do $$ begin
  -- pendiente: pedido online por el paciente, falta que el consultorio lo confirme
  -- rechazado: el consultorio no pudo confirmar el pedido
  create type estado_turno as enum ('pendiente', 'confirmado', 'rechazado', 'cancelado', 'atendido', 'ausente');
exception when duplicate_object then null; end $$;

-- ---------- Tablas ----------
create table if not exists perfiles (
  id         uuid primary key references auth.users on delete cascade,
  email      text,
  rol        rol not null default 'paciente',
  nombre     text,
  apellido   text,
  dni        text,
  creado_en  timestamptz not null default now()
);

create table if not exists pacientes (
  id          uuid primary key default gen_random_uuid(),
  dni         text unique,          -- puede faltar (ficha "a completar", por ejemplo importada del calendario)
  nombre      text not null,
  apellido    text not null,
  fecha_nac   date,
  telefono    text,
  email       text,
  direccion   text,
  notas       text,                 -- notas administrativas (no clínicas)
  usuario_id  uuid unique references perfiles(id) on delete set null,
  creado_en   timestamptz not null default now(),
  responsable_nombre  text,         -- si es menor de edad: madre, padre o tutor (para los documentos)
  responsable_dni     text,
  telefono_2  text                  -- teléfono secundario, opcional (por ejemplo, de un familiar)
);
alter table pacientes add column if not exists responsable_nombre text;
alter table pacientes add column if not exists responsable_dni text;
alter table pacientes add column if not exists telefono_2 text;
-- Ficha sin DNI: se permite (se completa en la primera visita), pero nunca vacío
alter table pacientes alter column dni drop not null;
alter table pacientes drop constraint if exists pacientes_dni_no_vacio;
alter table pacientes add constraint pacientes_dni_no_vacio check (dni is null or btrim(dni) <> '');

-- Antecedentes médicos: tabla aparte para que recepción no los vea.
create table if not exists antecedentes (
  paciente_id     uuid primary key references pacientes on delete cascade,
  texto           text not null default '',
  actualizado_en  timestamptz not null default now(),
  actualizado_por uuid references perfiles(id)
);

create table if not exists agenda_config (
  id                 int primary key default 1 check (id = 1),
  duracion           int not null default 60 check (duracion between 10 and 180),  -- minutos de cada turno
  intervalo          int not null default 30 check (intervalo between 5 and 120),   -- cada cuánto se ofrece un inicio
  margen_sobreturno  int not null default 60 check (margen_sobreturno between 0 and 180), -- extensión de la franja, solo para sobreturnos
  dias_visibles      int not null default 30 check (dias_visibles between 1 and 120),
  horas_cancelacion  int not null default 12 check (horas_cancelacion between 0 and 168)
);
alter table agenda_config add column if not exists intervalo int not null default 30 check (intervalo between 5 and 120);
alter table agenda_config add column if not exists margen_sobreturno int not null default 60 check (margen_sobreturno between 0 and 180);
insert into agenda_config (id) values (1) on conflict do nothing;

create table if not exists agenda_horarios (
  id     serial primary key,
  dia    smallint not null check (dia between 0 and 6),  -- 0 = domingo
  desde  time not null,
  hasta  time not null check (hasta > desde)
);
insert into agenda_horarios (dia, desde, hasta)
select * from (values (2, '15:00'::time, '21:00'::time), (4, '15:00', '21:00'), (6, '10:00', '14:00')) v
where not exists (select 1 from agenda_horarios);

-- Bloqueos: un día completo o un rango horario; opcionalmente repetido cada semana (mismo día que 'fecha')
-- desde 'fecha' hasta 'hasta_fecha' (vacío = sin fin). Los sobreturnos son lo único que puede ocupar un bloqueo.
create table if not exists agenda_bloqueos (
  id           uuid primary key default gen_random_uuid(),
  fecha        date not null,
  hora_desde   time,   -- vacías = todo el día
  hora_hasta   time,
  repetir      boolean not null default false,
  hasta_fecha  date,
  motivo       text,
  constraint bloqueo_horas check ((hora_desde is null) = (hora_hasta is null) and (hora_hasta is null or hora_hasta > hora_desde)),
  constraint bloqueo_repeticion check (hasta_fecha is null or (repetir and hasta_fecha >= fecha))
);
-- Actualización desde la versión anterior (una fila por fecha, sin rangos)
do $$ begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'agenda_bloqueos' and column_name = 'id') then
    alter table agenda_bloqueos drop constraint agenda_bloqueos_pkey;
    alter table agenda_bloqueos add column id uuid not null default gen_random_uuid() primary key;
    alter table agenda_bloqueos add column hora_desde time, add column hora_hasta time,
      add column repetir boolean not null default false, add column hasta_fecha date;
    alter table agenda_bloqueos add constraint bloqueo_horas check ((hora_desde is null) = (hora_hasta is null) and (hora_hasta is null or hora_hasta > hora_desde));
    alter table agenda_bloqueos add constraint bloqueo_repeticion check (hasta_fecha is null or (repetir and hasta_fecha >= fecha));
  end if;
end $$;
create index if not exists agenda_bloqueos_fecha on agenda_bloqueos (fecha);

create table if not exists turnos (
  id           uuid primary key default gen_random_uuid(),
  paciente_id  uuid not null references pacientes on delete cascade,
  inicio       timestamptz not null,
  duracion     int not null default 30,
  motivo       text,
  estado       estado_turno not null default 'confirmado',
  creado_por   text not null default 'personal' check (creado_por in ('paciente', 'personal')),
  creado_en    timestamptz not null default now(),
  cancelado_en timestamptz,  -- solo cuando lo cancela el propio paciente online (límite diario de pedidos)
  inicio_pedido timestamptz,  -- horario original, si el personal cambió el turno a otro horario
  cambio_ofrecido_en timestamptz,  -- cuándo se le ofreció otro horario por un pedido pendiente
  sobreturno   boolean not null default false,  -- turno de 30 min que da el personal en un hueco o fuera de horario
  cancelado_por text check (cancelado_por in ('paciente', 'consultorio')),  -- quién pidió la cancelación
  fin          timestamptz  -- inicio + duración; lo completa la base
);
alter table turnos add column if not exists cancelado_en timestamptz;
alter table turnos add column if not exists inicio_pedido timestamptz;
alter table turnos add column if not exists cambio_ofrecido_en timestamptz;
alter table turnos add column if not exists sobreturno boolean not null default false;
alter table turnos add column if not exists cancelado_por text check (cancelado_por in ('paciente', 'consultorio'));
alter table turnos add column if not exists fin timestamptz;
update turnos set fin = inicio + make_interval(mins => duracion) where fin is null;
alter table turnos alter column fin set not null;
create index if not exists turnos_paciente on turnos (paciente_id);
-- Nunca dos turnos activos superpuestos (un pedido pendiente también reserva su horario).
-- Reemplaza a la regla anterior, que solo impedía dos turnos a la misma hora exacta.
drop index if exists turnos_un_horario;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'turnos_sin_superposicion') then
    alter table turnos add constraint turnos_sin_superposicion
      exclude using gist (tstzrange(inicio, fin) with &&) where (estado not in ('cancelado', 'rechazado'));
  end if;
end $$;

-- Cada guardado del odontograma es una versión nueva (historial clínico inmutable).
create table if not exists odontogramas (
  id                 uuid primary key default gen_random_uuid(),
  paciente_id        uuid not null references pacientes on delete cascade,
  datos              jsonb not null,
  nota               text,
  creado_por         uuid references perfiles(id),
  creado_por_nombre  text,
  creado_en          timestamptz not null default now(),
  -- Correcciones: la última versión se puede corregir; lo que tenía antes queda guardado en "correcciones"
  corregido_en           timestamptz,
  corregido_por_nombre   text,
  correcciones           jsonb not null default '[]'
);
alter table odontogramas add column if not exists corregido_en timestamptz;
alter table odontogramas add column if not exists corregido_por_nombre text;
alter table odontogramas add column if not exists correcciones jsonb not null default '[]';
create index if not exists odontogramas_paciente on odontogramas (paciente_id, creado_en desc);

create table if not exists evoluciones (
  id                 uuid primary key default gen_random_uuid(),
  paciente_id        uuid not null references pacientes on delete cascade,
  texto              text not null,
  piezas             text,
  creado_por         uuid references perfiles(id),
  creado_por_nombre  text,
  creado_en          timestamptz not null default now()
);
create index if not exists evoluciones_paciente on evoluciones (paciente_id, creado_en desc);
-- Una evolución se puede editar (odontología y admin): queda marcada "Editado" con fecha y autor. La versión
-- anterior no se guarda; el registro de acciones anota la edición.
alter table evoluciones add column if not exists editado_en timestamptz;
alter table evoluciones add column if not exists editado_por_nombre text;

-- Resumen de la historia clínica que redacta la odontóloga (a partir de lo archivado en la ficha; sin IA).
-- Uno por paciente. Si visible_paciente, el paciente lo ve en Mi espacio → Historia clínica.
-- contenido: HTML simple del editor del sitio (párrafos, títulos, negrita, cursiva, listas); se limpia al mostrarlo.
create table if not exists historias_clinicas (
  paciente_id             uuid primary key references pacientes on delete cascade,
  contenido               text not null default '' check (length(contenido) <= 200000),
  visible_paciente        boolean not null default false,
  actualizado_en          timestamptz not null default now(),
  actualizado_por_nombre  text
);

-- Fotos clínicas, agrupadas en secciones (por ejemplo "Primera consulta 02/11/2026").
-- Los archivos están en Cloudflare R2 (pacientes/<paciente_id>/<foto_id>.jpg y -mini.jpg); el Worker
-- (worker/index.js) los sube, entrega y borra solo si la base se lo permite a quien lo pide.
create table if not exists foto_secciones (
  id                 uuid primary key default gen_random_uuid(),
  paciente_id        uuid not null references pacientes on delete cascade,
  titulo             text not null check (length(trim(titulo)) > 0),
  orden              int not null default 0,
  creado_por         uuid references perfiles(id),
  creado_por_nombre  text,
  creado_en          timestamptz not null default now()
);
create index if not exists foto_secciones_paciente on foto_secciones (paciente_id, orden);

create table if not exists fotos (
  id                 uuid primary key default gen_random_uuid(),
  paciente_id        uuid not null references pacientes on delete cascade,
  seccion_id         uuid references foto_secciones on delete set null,  -- sin sección: "Sin sección"
  orden              int not null default 0,
  ancho              int,
  alto               int,
  bytes              int,
  visible_paciente   boolean not null default false,  -- la ve el paciente en Mi espacio (la elige odontología)
  creado_por         uuid references perfiles(id),
  creado_por_nombre  text,
  creado_en          timestamptz not null default now()
);
create index if not exists fotos_paciente on fotos (paciente_id, seccion_id, orden);
create index if not exists fotos_seccion on fotos (seccion_id);
create index if not exists foto_secciones_creado_por on foto_secciones (creado_por);
create index if not exists fotos_creado_por on fotos (creado_por);

-- Lista de precios. La ve todo el personal; la editan contabilidad y admin.
-- precio vacío y activo = false: "no se realiza".
create table if not exists precios (
  id                      uuid primary key default gen_random_uuid(),
  servicio                text not null check (length(trim(servicio)) > 0),
  precio                  numeric(12,2) check (precio >= 0),
  moneda                  text not null default 'ARS' check (moneda in ('ARS', 'USD')),
  nota                    text,
  activo                  boolean not null default true,
  orden                   int not null default 0,
  creado_en               timestamptz not null default now(),
  actualizado_en          timestamptz,
  actualizado_por_nombre  text
);
create unique index if not exists precios_servicio on precios (lower(servicio));
-- Lista inicial (noviembre de 2025), solo si la tabla está vacía
insert into precios (servicio, precio, moneda, nota, activo, orden)
select * from (values
  ('Aparatos removibles', 400000, 'ARS', null, true, 0),
  ('Aparatos removibles inferior', 200000, 'ARS', null, true, 1),
  ('Apertura de urgencia', null, 'ARS', null, false, 2),
  ('Blanqueamiento ambulatorio', 50000, 'ARS', 'Por maxilar', true, 3),
  ('Blanqueamiento interno', null, 'ARS', null, false, 4),
  ('Blanqueamiento láser', 150000, 'ARS', 'Ambas arcadas', true, 5),
  ('Blanqueamiento láser, 2.ª sesión', 80000, 'ARS', null, true, 6),
  ('Botón', 5000, 'ARS', null, true, 7),
  ('Bracket metálico', 8000, 'ARS', null, true, 8),
  ('Bracket de porcelana', 10000, 'ARS', null, true, 9),
  ('Bucodental: evaluación FF. AA. o escolar', 20000, 'ARS', null, true, 10),
  ('Cajita porta brackets', 8000, 'ARS', null, true, 11),
  ('Caries compleja', 80000, 'ARS', null, true, 12),
  ('Caries compuesta', 70000, 'ARS', null, true, 13),
  ('Caries con surco inicial', 60000, 'ARS', null, true, 14),
  ('Carillas de resina', 100000, 'ARS', null, true, 15),
  ('Cepillo (x 2 unidades)', 6000, 'ARS', null, true, 16),
  ('Cepillo (unidad)', 3500, 'ARS', null, true, 17),
  ('Cepillo de ortodoncia', 5000, 'ARS', null, true, 18),
  ('Compostura simple: rebasado acrílico', 60000, 'ARS', null, true, 19),
  ('Consulta', 30000, 'ARS', null, true, 20),
  ('Consulta de ortodoncia', 30000, 'ARS', null, true, 21),
  ('Consulta de guardia', 50000, 'ARS', null, true, 22),
  ('Contención fija', 100000, 'ARS', null, true, 23),
  ('Contención final', 70000, 'ARS', 'Por maxilar', true, 24),
  ('Control de aparato removible', 35000, 'ARS', null, true, 25),
  ('Control de contención', 50000, 'ARS', null, true, 26),
  ('Control de ortodoncia invisible', 70000, 'ARS', null, true, 27),
  ('Control metálico', 56000, 'ARS', null, true, 28),
  ('Control de porcelana', 60000, 'ARS', null, true, 29),
  ('Control de tratamiento periodontal', 50000, 'ARS', null, true, 30),
  ('Corona provisoria', 50000, 'ARS', null, true, 31),
  ('Desgaste estético', 35000, 'ARS', null, true, 32),
  ('Extracción de resto mucoso', 60000, 'ARS', null, true, 33),
  ('Extracción', 90000, 'ARS', null, true, 34),
  ('Ferulización periodontal', 90000, 'ARS', null, true, 35),
  ('Flúor', 20000, 'ARS', null, true, 36),
  ('Gomas intermaxilares (x 100 unidades)', 8000, 'ARS', null, true, 37),
  ('Implante', 700, 'USD', null, true, 38),
  ('Incrustación de resina', 180000, 'ARS', null, true, 39),
  ('Instalación de brackets metálicos', 200000, 'ARS', null, true, 40),
  ('Instalación de brackets de porcelana', 250000, 'ARS', null, true, 41),
  ('Cepillos interdentales', 3000, 'ARS', null, true, 42),
  ('Kit de ortodoncia', 7000, 'ARS', null, true, 43),
  ('Levante de mordida', 10000, 'ARS', null, true, 44),
  ('Limpieza con brochita', 5000, 'ARS', null, true, 45),
  ('Limpieza de sarro', 75000, 'ARS', 'Ambos maxilares', true, 46),
  ('Ortodoncia invisible', 1800000, 'ARS', null, true, 47),
  ('Piercing dental / gema', 40000, 'ARS', null, true, 48),
  ('Pieza dentaria retenida mucosa', null, 'ARS', null, false, 49),
  ('Placa de bruxismo', 100000, 'ARS', null, true, 50),
  ('Placa de levante', 80000, 'ARS', null, true, 51),
  ('Prótesis de acrílico completa', 600000, 'ARS', 'Ambos maxilares', true, 52),
  ('Prótesis de acrílico parcial', 450000, 'ARS', 'Ambos maxilares', true, 53),
  ('Arañita flex (3 piezas)', 200000, 'ARS', null, true, 54),
  ('Prótesis flex parcial', 200000, 'ARS', 'Por maxilar. Ambos maxilares: $390.000', true, 55),
  ('Raspaje: retiro de cemento de aparatología fija', 50000, 'ARS', 'Por maxilar', true, 56),
  ('Reparación de puntos de contención fija', 30000, 'ARS', null, true, 57),
  ('Sellador de puntos y fisuras', 35000, 'ARS', null, true, 58),
  ('Tratamiento de conducto multirradicular', null, 'ARS', null, false, 59),
  ('Tratamiento de conducto unirradicular', null, 'ARS', null, false, 60),
  ('Tratamiento periodontal', 55000, 'ARS', 'Por sesión y por sector', true, 61),
  ('Tubo', 10000, 'ARS', null, true, 62),
  ('Urgencia de ortodoncia', null, 'ARS', null, false, 63)
) v(servicio, precio, moneda, nota, activo, orden)
where not exists (select 1 from precios);

-- Planes de tratamiento: prácticas (agrupadas por etapa) con piezas, cantidad y precio.
-- El total lo calcula la base. Un plan que ya se propuso no se borra: se marca "descartado".
create table if not exists planes (
  id                      uuid primary key default gen_random_uuid(),
  paciente_id             uuid not null references pacientes on delete cascade,
  titulo                  text not null check (length(trim(titulo)) > 0),
  estado                  text not null default 'borrador'
                          check (estado in ('borrador', 'propuesto', 'aceptado', 'en_curso', 'terminado', 'descartado')),
  items                   jsonb not null default '[]' check (jsonb_typeof(items) = 'array'),
                          -- [{ "etapa": "...", "practica": "...", "piezas": "16, 21", "cantidad": 1, "precio": 50000, "descuento": 10 }]
                          -- descuento de cada práctica: porcentaje (opcional)
  descuento               numeric(5,2) not null default 0 check (descuento between 0 and 100),  -- porcentaje sobre el total
  descuento_monto         numeric(12,2) not null default 0 check (descuento_monto >= 0),     -- o un monto fijo en pesos
  forma_pago              text,
  notas                   text,
  validez                 date,  -- hasta cuándo se mantiene el presupuesto
  total                   numeric(12,2) not null default 0,
  creado_por              uuid references perfiles(id),
  creado_por_nombre       text,
  creado_en               timestamptz not null default now(),
  actualizado_en          timestamptz,
  actualizado_por_nombre  text,
  aceptado_en             timestamptz
);
alter table planes add column if not exists descuento_monto numeric(12,2) not null default 0 check (descuento_monto >= 0);
create index if not exists planes_paciente on planes (paciente_id, creado_en desc);
create index if not exists planes_creado_por on planes (creado_por);

-- Planes de tratamiento anteriores al sistema: se suben desde un Word o un PDF (el sitio pasa el texto a la
-- página) y se editan ahí. Lo gestiona el personal, como los planes; el paciente los ve solo si visible_paciente.
-- contenido: HTML simple del editor del sitio; se limpia al mostrarlo.
create table if not exists planes_anteriores (
  id                  uuid primary key default gen_random_uuid(),
  paciente_id         uuid not null references pacientes on delete cascade,
  titulo              text not null check (length(trim(titulo)) > 0),
  contenido           text not null default '' check (length(contenido) <= 500000),
  archivo_nombre      text,  -- del Word/PDF del que salió (el archivo no se guarda)
  visible_paciente    boolean not null default false,
  creado_por          uuid references perfiles(id),
  creado_por_nombre   text,
  creado_en           timestamptz not null default now(),
  editado_en          timestamptz,
  editado_por_nombre  text
);
create index if not exists planes_anteriores_paciente on planes_anteriores (paciente_id, creado_en desc);
create index if not exists planes_anteriores_creado_por on planes_anteriores (creado_por);

-- Pagos: lo que se le factura al paciente y lo que paga. Saldo = facturado - pagado (positivo: debe;
-- negativo: a favor). Si "paga justo", la base copia el facturado en lo pagado.
-- Comprobante opcional (imagen o PDF de hasta 1 MB) en Cloudflare R2: comprobantes/<paciente_id>/<pago_id>.
-- Lo sube, entrega y borra el Worker, con los mismos permisos que la fila.
create table if not exists pagos (
  id                      uuid primary key default gen_random_uuid(),
  paciente_id             uuid not null references pacientes on delete cascade,
  fecha                   date not null default (now() at time zone 'America/Argentina/Buenos_Aires')::date,
  facturado               numeric(12,2) not null default 0 check (facturado >= 0),
  paga_justo              boolean not null default true,
  pagado                  numeric(12,2) not null default 0 check (pagado >= 0),
  comentario              text,
  comprobante_tipo        text check (comprobante_tipo in ('image/jpeg', 'image/png', 'image/webp', 'application/pdf')),
  comprobante_nombre      text,
  comprobante_bytes       int check (comprobante_bytes between 1 and 1048576),
  creado_por              uuid references perfiles(id),
  creado_por_nombre       text,
  creado_en               timestamptz not null default now(),
  actualizado_en          timestamptz,
  actualizado_por_nombre  text,
  constraint pago_con_monto check (facturado > 0 or pagado > 0)
);
create index if not exists pagos_paciente on pagos (paciente_id, fecha desc);
create index if not exists pagos_fecha on pagos (fecha);
create index if not exists pagos_creado_por on pagos (creado_por);

-- Plantillas de documentos (contrato, indicaciones...). Las edita el admin desde el Panel.
-- Formato del texto: "# " título, "1. " cláusula numerada, "- " viñeta, **negrita**, ____ línea para completar a mano.
-- Campos {{...}}: paciente, dni, domicilio, responsable, responsable_dni, fecha, profesional, matricula, consultorio;
-- cualquier otro (por ejemplo {{controles_mensuales}}) se pide al generar el documento.
create table if not exists plantillas (
  id                      uuid primary key default gen_random_uuid(),
  nombre                  text not null check (length(trim(nombre)) > 0),
  contenido               text not null default '',
  activa                  boolean not null default true,
  orden                   int not null default 0,
  creado_en               timestamptz not null default now(),
  actualizado_en          timestamptz,
  actualizado_por_nombre  text
);
-- Textos iniciales (de los documentos del consultorio), solo si la tabla está vacía
insert into plantillas (nombre, contenido, orden)
select * from (values
  ('Contrato de ortodoncia', '# CONTRATO DE ORTODONCIA

Entre Dra. D’Ambrosio Florencia {{matricula}}, con domicilio en Jean Jaures 568, Campana, en su calidad de prestadora, y por la otra {{paciente}}, acreditando identidad con el DNI {{dni}} y domicilio en {{domicilio}}, quien en adelante será denominado “el paciente”{{#menor}}, en caso de ser menor de edad, representado por {{responsable}} con DNI {{responsable_dni}} en calidad de padre, madre/tutor{{/menor}}, se celebra el presente, conforme las siguientes cláusulas y condiciones:

1. El presente tiene por objeto regular el compromiso asumido por las partes bajo los cuales el paciente recibirá el tratamiento de ortodoncia proporcionado por el prestador.
1. El tratamiento tendrá una duración aproximada de {{controles_mensuales}} controles mensuales, dependiendo, en principio, de la evaluación de la salud bucal del paciente; para el caso que esto suceda, el prestador no tendrá responsabilidad del retardo del tratamiento, brindando el paciente su consentimiento. Por otro lado, también dependerá de que el paciente concurra regularmente a los controles mensuales y lleve a cabo el tratamiento indicado por el profesional.
1. El paciente se compromete a asistir a los controles mensuales establecidos por el profesional, sin excepción, quedando en pleno conocimiento de que son fundamentales para asegurar el éxito del tratamiento, como también para garantizar el adecuado ajuste del aparato de ortodoncia. Se deja expresamente aclarado que la periodicidad de los controles se puede ver modificada por parte del profesional por razones clínicas (avisando con anticipación).
1. El paciente, quien fue informado de manera cierta sobre el pago mensual correspondiente al tratamiento, se obliga comprometiéndose a realizar en cada control el pago de dicho servicio, dejando constancia de que es de su pleno conocimiento y aceptación que dicho valor se incrementará conforme actualización por parte del prestador, incremento que será tomado conforme incidencia de la economía en nuestro país, cada tres meses.
1. Para el caso de que el paciente incumpla con esta obligación y el prestador no reciba el pago de 3 controles consecutivos, el mismo tendrá el derecho de suspender el servicio.
1. En caso de que el paciente no asista a una cita de control mensual sin dar aviso y/o sin reprogramar su turno, el mismo devengará un interés del 30 % mensual acumulado, en forma de cargo adicional.
1. El paciente se responsabiliza de cumplir con las citas; el incumplimiento por ausencia recarga toda la responsabilidad, ya que está en conocimiento de que dicha ausencia afectaría el progreso de su tratamiento.
1. El paciente asume el compromiso de tratar al personal con prudencia, cordialidad y respeto en general; con el mismo respeto será atendido.
1. El prestador se compromete a realizar el tratamiento con la debida diligencia conforme a los estándares profesionales reconocidos; sin embargo, el paciente entiende y acepta que los resultados del tratamiento pueden variar y que no se garantiza un resultado perfecto, dado que depende de diversos factores, como el estado de salud bucal y general del paciente y el cumplimiento del paciente con los controles e indicaciones brindados por el profesional.
1. El paciente puede terminar el contrato en cualquier momento del tratamiento, para lo cual debe estar al día con los pagos y preavisar al prestador. Si el paciente decide retirar la aparatología antes de obtener el alta, debe abonar la rescisión y los raspajes para su retiro.
1. Al firmar este acuerdo, el paciente o su tutor han sido cabalmente informados, reconocen haber leído los términos y condiciones y manifiestan su conformidad, aceptación y compromiso relacionados a su tratamiento de ortodoncia.
1. Autorizo el uso de mi imagen y voz en fotos y videos para ser difundidos en redes sociales, folletos y gráfica, al solo efecto profesional, relacionado a promociones y campañas, sin limitación de tiempo, a excepción de ser solicitado.
1. A todo efecto las partes asumen la ley aplicable; en caso de discrepancias o controversias derivadas del presente, las partes se comprometen a intentar resolverlas de manera amistosa, a través de mediación; si no fuera posible, se someten a la jurisdicción de los tribunales competentes.
1. El paciente se compromete a cumplir con su plan de tratamiento, explicado con anticipación, y comprende que los tejidos biológicos pueden sufrir consecuencias graves (pérdida de piezas dentarias, reabsorción ósea, movilidad, parálisis facial, muerte, etc.) en caso de no respetarlo.

Firma ______________________________
Aclaración ______________________________
DNI ______________________________
Lugar y fecha ______________________________
', 0),
  ('Cuidados post-instalación de brackets', '# CUIDADOS POST-INSTALACIÓN DE BRACKETS

Paciente: **{{paciente}}** · {{fecha}}

1. NO COMER DURANTE AL MENOS 1 HORA. SE PUEDEN INGERIR LÍQUIDOS.
1. SI SIENTE MOLESTIA/DOLOR PUEDE TOMAR PARACETAMOL, NO MÁS DE 3 DÍAS. SI EL DOLOR PERSISTE, CONSULTAR.
1. SI RASPA, PINCHA O GENERA LLAGAS, UTILIZAR CERA DE ORTODONCIA: COLOCAR UN TROCITO SOBRE EL METAL.
1. NO CONSUMIR ALIMENTOS QUE GENEREN EFECTO “PALANCA”, POR EJEMPLO:
  - ALIMENTOS DUROS: TOSTADAS, GALLETITAS, SÁNDWICH, MANÍ, FRUTAS SECAS.
  - ALIMENTOS BLANDOS: PAN, GOMITAS, CARAMELOS MASTICABLES, CHICLE.
1. NO ALIMENTARSE CON LAS MANOS: SIEMPRE UTILIZAR CUCHILLO Y TENEDOR, CORTAR EN TROZOS PEQUEÑOS.
1. HIGIENIZARSE LUEGO DE CADA COMIDA, CON CEPILLO, PASTA E INTERDENTALES.
1. SI SE DESPRENDE UN BRACKET, INFORMAR CUANTO ANTES AL PROFESIONAL.
', 1),
  ('Indicaciones post cirugía', '# INDICACIONES POST CIRUGÍA

- **NO FUMAR:** el humo del cigarrillo irrita los tejidos operados y puede retrasar la curación de las heridas, aumentando el riesgo de infección.
- **REPOSO:** durante los dos o tres días posteriores a la cirugía mantené reposo, limitando la actividad física, los deportes y el levantamiento de peso; así evitás el sangrado en la zona quirúrgica. No te expongas al sol ni a lugares de mucha temperatura.
- **MEDICACIÓN:** es natural sentir dolor o molestias luego de la cirugía. Para aliviarlos, te recordamos tomar la medicación indicada por tu odontóloga.
- **INFLAMACIÓN:** es normal que se hinche la zona. Para reducirlo, colocá una bolsa de hielo en la zona, evitando que esté en contacto directo con la piel.
- **HIGIENE DE TU BOCA:** evitá escupir, enjuagar o succionar durante las primeras 24 h luego de la cirugía. La higiene bucal debe ser la habitual, evitando el cepillado directo sobre la zona de la herida para no alterar la cicatrización.
- **HEMORRAGIA:** es normal que salga un poco de sangre de la herida. En ese caso, doblá una gasa y colocala en la zona haciendo presión durante 30 minutos. Si el sangrado continúa, consultá a tu odontóloga.
- **USO DE PRÓTESIS:** si usás algún tipo de prótesis, evitá colocártela durante las 48 h posteriores a la cirugía.
- **ALIMENTACIÓN:** evitá comer hasta que hayan pasado los efectos de la anestesia. Tomá líquidos fríos. Se recomienda no consumir bebidas alcohólicas ni calientes, lácteos, ni alimentos grasos, duros, con semillas o muy pequeños, porque pueden quedar restos en la herida.
- **CÓMO DESCANSAR:** durante la primera noche colocá dos almohadas para que tu cabeza quede más alta; así evitás la inflamación en la zona quirúrgica.

**Ante cualquier inquietud o inconveniente, comunicate por WhatsApp al 3487-728866.**
', 2),
  ('Consentimiento informado – Extracción', '# CONSENTIMIENTO INFORMADO – EXTRACCIÓN

Lugar y fecha: Campana, {{fecha}}

El/la que suscribe, {{paciente}}, DNI {{dni}}, con domicilio en {{domicilio}}, otorgo mi consentimiento a {{tratamiento}}, propuesto por {{profesional}} ({{matricula}}).{{#menor}} Por ser menor de edad, firma en su representación {{responsable}}, DNI {{responsable_dni}}, en calidad de padre, madre o tutor.{{/menor}}

A tal propósito declaro haber sido informado/a y haber comprendido acabadamente la conveniencia de la extracción del elemento {{pieza}} y las consecuencias de no llevar a cabo dicho tratamiento, así como las complicaciones que pudieren asociarse con la mencionada extracción, las cuales incluyen (aunque no se limitan a) las siguientes:

- Molestias postoperatorias que pueden durar desde unas horas hasta varios días, para lo cual se administrará medicación en caso de ser necesario.
- Tumefacción postoperatoria del área gingival en la vecindad del diente extraído o tumefacción facial, las cuales pueden persistir durante varios días.
- Infección, para la cual se indicará medicación.
- Trismus (limitación de la apertura de la boca), que usualmente dura algunos días pero puede persistir durante un período más prolongado.
- Posibilidad de producirse una comunicación bucosinusal (______________________).
- Parestesia (pérdida de sensibilidad).
- Alveolitis (infección del alvéolo, para lo cual se indicará medicación).
- Fractura del elemento (y excepcionalmente ósea).

## Indicaciones

Cuando llegue a su casa, después de la operación, conviene guardar reposo por algunas horas, con la cabeza en alto. Colocar una bolsa de hielo en la cara, sobre la región operada, durante quince minutos, con quince minutos de descanso, por el término de varias horas. Con este método se logra combatir el edema (hinchazón) postoperatorio.

No realizar enjuagues hasta que hayan pasado por lo menos 6 horas desde el momento de la intervención. La gasa protectora de la herida colocada por el profesional en el consultorio debe retirarse al cabo de 1 hora de finalizada la intervención. Si le sangra en horas durante las cuales no pudiera concurrir al consultorio, haga un bollo de gasa esterilizada del tamaño de una nuez y aplíquelo sobre la herida, apretando fuertemente con los dientes antagonistas. Consérvelo en su sitio hasta que vuelva al consultorio, lo que ha de ser lo antes posible. No ingiera alimentos muy calientes (sopas) ni realice succiones con mucha fuerza (mate), pues puede disolverse el coágulo sanguíneo y provocar hemorragias o infecciones.

## Medicación indicada

________________________________________________
________________________________________________

Todas mis dudas han sido aclaradas y estoy completamente de acuerdo con lo consignado en esta fórmula de consentimiento. Si al momento de la intervención surgiera una situación anatomopatológica distinta y más grave que la prevista, doy mi consentimiento para que se actúe del modo más conocido, según la ciencia y conciencia, respecto a lo programado, por el exclusivo interés de mi salud.

Asimismo, doy mi consentimiento para la administración de la anestesia local que se aplicará para la realización de dicho tratamiento, y me comprometo a regresar a la próxima consulta el día ______________ a las ________ h.

Firma del paciente o representante ______________________________
Aclaración ______________________________
Firma del profesional ______________________________
', 3)
) v(nombre, contenido, orden)
where not exists (select 1 from plantillas);

-- Documentos generados para un paciente. El texto queda guardado tal como se imprimió (si después se cambia
-- la plantilla, lo entregado no cambia). La copia firmada (imagen o PDF de hasta 3 MB) va a Cloudflare R2:
-- documentos/<paciente_id>/<documento_id>, a través del Worker.
create table if not exists documentos (
  id                      uuid primary key default gen_random_uuid(),
  paciente_id             uuid not null references pacientes on delete cascade,
  plantilla_id            uuid references plantillas on delete set null,
  titulo                  text not null check (length(trim(titulo)) > 0),
  contenido               text not null,
  datos                   jsonb not null default '{}',  -- valores con que se completó
  firmado                 boolean not null default false,
  firmado_en              timestamptz,
  firmado_por_nombre      text,
  archivo_tipo            text check (archivo_tipo in ('image/jpeg', 'image/png', 'image/webp', 'application/pdf')),
  archivo_nombre          text,
  archivo_bytes           int check (archivo_bytes between 1 and 3145728),
  creado_por              uuid references perfiles(id),
  creado_por_nombre       text,
  creado_en               timestamptz not null default now()
);
create index if not exists documentos_paciente on documentos (paciente_id, creado_en desc);
create index if not exists documentos_plantilla on documentos (plantilla_id);
create index if not exists documentos_creado_por on documentos (creado_por);

-- Índices para las columnas de autoría (sugeridos por el analizador de Supabase)
create index if not exists antecedentes_actualizado_por on antecedentes (actualizado_por);
create index if not exists odontogramas_creado_por on odontogramas (creado_por);
create index if not exists evoluciones_creado_por on evoluciones (creado_por);

-- ---------- Funciones de ayuda para permisos ----------
create or replace function mi_rol() returns rol
language sql stable security definer set search_path = public as $$
  select rol from perfiles where id = auth.uid()
$$;

create or replace function es_personal() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(mi_rol() in ('recepcion', 'odontologia', 'admin'), false)
$$;

create or replace function es_clinico() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(mi_rol() in ('odontologia', 'admin'), false)
$$;

-- Puede editar precios y ver toda la contabilidad: contabilidad y admin
create or replace function es_contable() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(mi_rol()::text in ('contabilidad', 'admin'), false)
$$;

create or replace function mi_paciente_id() returns uuid
language sql stable security definer set search_path = public as $$
  select id from pacientes where usuario_id = auth.uid()
$$;

create or replace function mi_nombre() returns text
language sql stable security definer set search_path = public as $$
  select trim(coalesce(nombre, '') || ' ' || coalesce(apellido, '')) from perfiles where id = auth.uid()
$$;

-- ---------- Alta automática al registrarse ----------
-- 1) Al registrarse se crea el perfil (rol paciente).
create or replace function al_registrarse() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  m jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
begin
  insert into perfiles (id, email, rol, nombre, apellido, dni)
  values (new.id, new.email, 'paciente', m->>'nombre', m->>'apellido', nullif(trim(m->>'dni'), ''))
  on conflict (id) do nothing;
  return new;
end $$;

-- 2) La ficha se vincula recién cuando el email está confirmado, para que nadie
--    pueda quedarse con la ficha de otra persona registrándose con su DNI. Con el DNI del registro:
--   * sin ficha previa con ese DNI: crea la ficha y la vincula;
--   * con ficha previa y mismo email: la vincula;
--   * con ficha previa y otro email: queda pendiente para que recepción la vincule.
--   * sin ficha con ese DNI pero con una ficha SIN DNI que parece suya: si tiene el mismo email, la vincula y le
--     completa el DNI; si coinciden nombre y apellido, no crea otra: queda pendiente para que recepción la vincule.
create or replace function normalizar_nombre(t text) returns text
language sql immutable set search_path = public as $$
  select lower(translate(btrim(regexp_replace(coalesce(t, ''), '\s+', ' ', 'g')), 'ÁÉÍÓÚÜÑáéíóúüñ', 'AEIOUUNaeiouun'))
$$;

create or replace function al_confirmar_email() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  m jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  v_dni text := nullif(trim(m->>'dni'), '');
  v_pac pacientes%rowtype;
begin
  if new.email_confirmed_at is null or v_dni is null then return new; end if;
  if tg_op = 'UPDATE' and old.email_confirmed_at is not null then return new; end if;
  if exists (select 1 from pacientes where usuario_id = new.id) then return new; end if;

  select * into v_pac from pacientes where dni = v_dni;
  if not found then
    -- ¿Tiene una ficha cargada sin DNI?
    select * into v_pac from pacientes
    where dni is null and usuario_id is null and coalesce(email, '') <> '' and lower(email) = lower(new.email)
    limit 1;
    if found then
      update pacientes set usuario_id = new.id, dni = v_dni where id = v_pac.id;
      return new;
    end if;
    if exists (select 1 from pacientes where dni is null and usuario_id is null
               and normalizar_nombre(apellido) = normalizar_nombre(m->>'apellido')
               and normalizar_nombre(nombre) = normalizar_nombre(m->>'nombre')) then
      return new;  -- queda en "cuentas sin vincular"
    end if;
    insert into pacientes (dni, nombre, apellido, fecha_nac, telefono, email, usuario_id)
    values (v_dni, coalesce(m->>'nombre', ''), coalesce(m->>'apellido', ''),
            nullif(m->>'fecha_nac', '')::date, m->>'telefono', new.email, new.id);
  elsif v_pac.usuario_id is null and lower(coalesce(v_pac.email, '')) = lower(new.email) then
    update pacientes set usuario_id = new.id where id = v_pac.id;
  end if;
  return new;
end $$;

-- Los disparadores corren en orden alfabético: primero el perfil, después la ficha.
drop trigger if exists al_registrarse on auth.users;
drop trigger if exists smiles_1_perfil on auth.users;
create trigger smiles_1_perfil after insert on auth.users
  for each row execute function al_registrarse();
drop trigger if exists smiles_2_vincular_ficha on auth.users;
create trigger smiles_2_vincular_ficha after insert or update of email_confirmed_at on auth.users
  for each row execute function al_confirmar_email();

-- Al vincular una cuenta a una ficha sin DNI, la ficha toma el DNI con el que se registró la cuenta
-- (si no lo tiene ya otra ficha).
create or replace function completar_dni_al_vincular() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.usuario_id is not null and new.usuario_id is distinct from old.usuario_id and new.dni is null then
    new.dni := (select p.dni from perfiles p
                where p.id = new.usuario_id and nullif(btrim(p.dni), '') is not null
                  and not exists (select 1 from pacientes x where x.dni = p.dni and x.id <> new.id));
  end if;
  return new;
end $$;
revoke execute on function completar_dni_al_vincular() from public, anon, authenticated;
drop trigger if exists completar_dni on pacientes;
create trigger completar_dni before update of usuario_id on pacientes
  for each row execute function completar_dni_al_vincular();

-- Solo un admin puede cambiar roles, y nunca el propio.
-- (Desde el SQL Editor, sin usuario, sí se permite: así se crea el primer admin.)
create or replace function proteger_rol() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.rol is distinct from old.rol and auth.uid() is not null then
    if mi_rol() <> 'admin' then raise exception 'No tenés permiso para cambiar roles.'; end if;
    if new.id = auth.uid() then raise exception 'No podés cambiar tu propio rol.'; end if;
  end if;
  return new;
end $$;

drop trigger if exists proteger_rol on perfiles;
create trigger proteger_rol before update on perfiles
  for each row execute function proteger_rol();

-- ---------- Seguridad por filas (RLS) ----------
alter table perfiles         enable row level security;
alter table pacientes        enable row level security;
alter table antecedentes     enable row level security;
alter table agenda_config    enable row level security;
alter table agenda_horarios  enable row level security;
alter table agenda_bloqueos  enable row level security;
alter table turnos           enable row level security;
alter table odontogramas     enable row level security;
alter table evoluciones      enable row level security;
alter table foto_secciones   enable row level security;
alter table fotos            enable row level security;
alter table planes           enable row level security;
alter table precios          enable row level security;
alter table pagos            enable row level security;
alter table plantillas       enable row level security;
alter table documentos       enable row level security;
alter table planes_anteriores  enable row level security;
alter table historias_clinicas enable row level security;

-- Borra políticas previas para poder re-ejecutar el script
do $$ declare r record; begin
  for r in select policyname, tablename from pg_policies where schemaname = 'public' loop
    execute format('drop policy %I on %I', r.policyname, r.tablename);
  end loop;
end $$;

-- Las funciones van entre (select ...) para que se evalúen una vez por consulta y no una vez por fila.

-- perfiles
create policy "ver perfil propio o personal" on perfiles for select to authenticated
  using (id = (select auth.uid()) or (select es_personal()));
create policy "admin edita perfiles" on perfiles for update to authenticated
  using ((select mi_rol()) = 'admin') with check ((select mi_rol()) = 'admin');

-- pacientes
create policy "personal y el propio paciente ven la ficha" on pacientes for select to authenticated
  using ((select es_personal()) or usuario_id = (select auth.uid()));
create policy "personal crea fichas" on pacientes for insert to authenticated
  with check ((select es_personal()));
create policy "personal edita fichas" on pacientes for update to authenticated
  using ((select es_personal())) with check ((select es_personal()));
create policy "admin borra fichas" on pacientes for delete to authenticated
  using ((select mi_rol()) = 'admin');

-- antecedentes: solo odontología y admin
create policy "clinico gestiona antecedentes" on antecedentes for all to authenticated
  using ((select es_clinico())) with check ((select es_clinico()));

-- agenda: lectura pública (el sitio muestra los horarios), edición recepción/admin
create policy "agenda visible" on agenda_config for select to anon, authenticated using (true);
create policy "agenda editable" on agenda_config for update to authenticated
  using ((select mi_rol()) in ('recepcion', 'admin')) with check ((select mi_rol()) in ('recepcion', 'admin'));

create policy "horarios visibles" on agenda_horarios for select to anon, authenticated using (true);
create policy "horarios: agregar" on agenda_horarios for insert to authenticated
  with check ((select mi_rol()) in ('recepcion', 'admin'));
create policy "horarios: modificar" on agenda_horarios for update to authenticated
  using ((select mi_rol()) in ('recepcion', 'admin')) with check ((select mi_rol()) in ('recepcion', 'admin'));
create policy "horarios: quitar" on agenda_horarios for delete to authenticated
  using ((select mi_rol()) in ('recepcion', 'admin'));

create policy "bloqueos visibles" on agenda_bloqueos for select to anon, authenticated using (true);
create policy "bloqueos: agregar" on agenda_bloqueos for insert to authenticated
  with check ((select mi_rol()) in ('recepcion', 'admin'));
create policy "bloqueos: modificar" on agenda_bloqueos for update to authenticated
  using ((select mi_rol()) in ('recepcion', 'admin')) with check ((select mi_rol()) in ('recepcion', 'admin'));
create policy "bloqueos: quitar" on agenda_bloqueos for delete to authenticated
  using ((select mi_rol()) in ('recepcion', 'admin'));

-- turnos: el paciente solo ve los suyos; los pide (quedan pendientes) y cancela con las funciones de abajo
create policy "ver turnos" on turnos for select to authenticated
  using ((select es_personal()) or paciente_id = (select mi_paciente_id()));
create policy "personal crea turnos" on turnos for insert to authenticated
  with check ((select es_personal()));
create policy "personal edita turnos" on turnos for update to authenticated
  using ((select es_personal())) with check ((select es_personal()));

-- odontogramas: los ve odontología/admin, que es quien crea versiones nuevas
-- Por ahora el paciente NO ve su odontograma (en Mi espacio la sección dice "en desarrollo"; etapa 5 en pausa).
-- Para volver a mostrárselo: or paciente_id = (select mi_paciente_id())
create policy "ver odontogramas" on odontogramas for select to authenticated
  using ((select es_clinico()));
create policy "clinico registra odontograma" on odontogramas for insert to authenticated
  with check ((select es_clinico()) and creado_por = (select auth.uid()));
-- Corregir: la última versión, quien la creó o admin, en cualquier momento (queda registro en "correcciones").
-- Borrar: lo mismo, pero solo dentro de las 48 h de creada. "Solo la última" lo controla corregir_odontograma().
create policy "autor o admin corrige odontograma" on odontogramas for update to authenticated
  using ((select es_clinico()) and (creado_por = (select auth.uid()) or (select mi_rol()) = 'admin'))
  with check ((select es_clinico()) and (creado_por = (select auth.uid()) or (select mi_rol()) = 'admin'));
create policy "autor o admin borra odontograma reciente" on odontogramas for delete to authenticated
  using ((select es_clinico()) and (creado_por = (select auth.uid()) or (select mi_rol()) = 'admin')
         and creado_en > now() - interval '48 hours');

-- fotos y secciones: las gestiona odontología/admin. El paciente ve (solo ver) las fotos suyas que se marcaron
-- como visibles, y los títulos de las secciones donde están.
create policy "clinico gestiona secciones de fotos" on foto_secciones for all to authenticated
  using ((select es_clinico())) with check ((select es_clinico()));
create policy "clinico gestiona fotos" on fotos for all to authenticated
  using ((select es_clinico())) with check ((select es_clinico()));
create policy "paciente ve sus fotos visibles" on fotos for select to authenticated
  using (visible_paciente and paciente_id = (select mi_paciente_id()));
create policy "paciente ve las secciones de sus fotos visibles" on foto_secciones for select to authenticated
  using (paciente_id = (select mi_paciente_id())
         and exists (select 1 from fotos f where f.seccion_id = foto_secciones.id and f.visible_paciente));

-- planes de tratamiento: recepción, odontología y admin. El paciente ve (solo ver) los suyos desde que se le
-- proponen: no los borradores ni los descartados.
create policy "personal gestiona planes" on planes for all to authenticated
  using ((select es_personal())) with check ((select es_personal()));
create policy "paciente ve sus planes" on planes for select to authenticated
  using (paciente_id = (select mi_paciente_id()) and estado in ('propuesto', 'aceptado', 'en_curso', 'terminado'));

-- planes anteriores (Word/PDF): como los planes; el paciente ve los marcados como visibles
create policy "personal gestiona planes anteriores" on planes_anteriores for all to authenticated
  using ((select es_personal())) with check ((select es_personal()));
create policy "paciente ve sus planes anteriores" on planes_anteriores for select to authenticated
  using (paciente_id = (select mi_paciente_id()) and visible_paciente);

-- precios: los ve todo el personal (y contabilidad); los editan contabilidad y admin
create policy "personal ve precios" on precios for select to authenticated
  using ((select es_personal()) or (select es_contable()));
create policy "contabilidad edita precios" on precios for all to authenticated
  using ((select es_contable())) with check ((select es_contable()));

-- pagos: los cargan y corrigen recepción y admin; solo admin borra; contabilidad los ve.
-- Odontología no ve los pagos: solo el saldo (función saldos_pacientes).
create policy "caja y contabilidad ven pagos" on pagos for select to authenticated
  using ((select mi_rol())::text in ('recepcion', 'admin', 'contabilidad'));
create policy "recepcion carga pagos" on pagos for insert to authenticated
  with check ((select mi_rol())::text in ('recepcion', 'admin'));
create policy "recepcion corrige pagos" on pagos for update to authenticated
  using ((select mi_rol())::text in ('recepcion', 'admin')) with check ((select mi_rol())::text in ('recepcion', 'admin'));
create policy "admin borra pagos" on pagos for delete to authenticated
  using ((select mi_rol()) = 'admin');

-- plantillas: las usa todo el personal; las edita el admin
create policy "personal ve plantillas" on plantillas for select to authenticated
  using ((select es_personal()));
create policy "admin edita plantillas" on plantillas for all to authenticated
  using ((select mi_rol()) = 'admin') with check ((select mi_rol()) = 'admin');

-- documentos: recepción, odontología y admin (un documento firmado solo lo borra el admin: preparar_documento)
create policy "personal gestiona documentos" on documentos for all to authenticated
  using ((select es_personal())) with check ((select es_personal()));

-- evoluciones: solo odontología/admin
create policy "clinico ve evoluciones" on evoluciones for select to authenticated
  using ((select es_clinico()));
create policy "clinico registra evoluciones" on evoluciones for insert to authenticated
  with check ((select es_clinico()) and creado_por = (select auth.uid()));
create policy "clinico edita evoluciones" on evoluciones for update to authenticated
  using ((select es_clinico())) with check ((select es_clinico()));

-- resumen de historia clínica: lo escriben odontología/admin; el paciente ve el suyo si está marcado visible
create policy "clinico gestiona historias" on historias_clinicas for all to authenticated
  using ((select es_clinico())) with check ((select es_clinico()));
create policy "paciente ve su historia" on historias_clinicas for select to authenticated
  using (paciente_id = (select mi_paciente_id()) and visible_paciente);

-- ---------- Funciones que usan los pacientes y el personal ----------

-- ¿El rango [p_inicio, p_fin) cae en algún bloqueo? (en hora argentina)
create or replace function bloqueado(p_inicio timestamptz, p_fin timestamptz)
returns boolean
language sql stable security definer set search_path = public as $$
  with x as (
    select p_inicio at time zone 'America/Argentina/Buenos_Aires' as i, p_fin at time zone 'America/Argentina/Buenos_Aires' as f
  )
  select exists (
    select 1 from agenda_bloqueos b, x
    where (case when b.repetir
                then x.i::date >= b.fecha and (b.hasta_fecha is null or x.i::date <= b.hasta_fecha)
                     and extract(dow from x.i) = extract(dow from b.fecha)
                else x.i::date = b.fecha end)
      and (b.hora_desde is null or (x.i::time < b.hora_hasta and (x.f::time > b.hora_desde or x.f::date > x.i::date)))
  )
$$;

-- Horarios libres para pedir turno (no expone quién tiene los otros turnos).
-- Un inicio cada 'intervalo' minutos; el turno completo ('duracion') tiene que entrar en la franja,
-- no superponerse con otro turno activo y no caer en un bloqueo.
create or replace function horarios_libres(desde date, dias int)
returns setof timestamptz
language sql stable security definer set search_path = public as $$
  with c as (select duracion, intervalo from agenda_config where id = 1),
  d as (select (desde + g)::date as fecha from generate_series(0, least(greatest(dias, 1), 120) - 1) g),
  s as (
    select distinct ((d.fecha + h.desde) + make_interval(mins => k * c.intervalo)) at time zone 'America/Argentina/Buenos_Aires' as inicio,
           c.duracion
    from d
    join agenda_horarios h on h.dia = extract(dow from d.fecha)
    cross join c
    cross join lateral generate_series(0, floor((extract(epoch from (h.hasta - h.desde)) / 60 - c.duracion) / c.intervalo)::int) k
  )
  select s.inicio from s
  where s.inicio > now() + interval '1 hour'
    and not bloqueado(s.inicio, s.inicio + make_interval(mins => s.duracion))
    and not exists (select 1 from turnos t
                    where t.estado not in ('cancelado', 'rechazado')
                      and t.inicio < s.inicio + make_interval(mins => s.duracion) and t.fin > s.inicio)
  order by s.inicio
$$;

-- Huecos para sobreturnos (solo el personal): 30 minutos, desde 'margen_sobreturno' antes hasta
-- 'margen_sobreturno' después de cada franja. Pueden caer en un bloqueo; nunca sobre otro turno.
create or replace function horarios_sobreturno(desde date, dias int)
returns setof timestamptz
language plpgsql stable security definer set search_path = public as $$
begin
  if not es_personal() then raise exception 'No tenés permiso para dar sobreturnos.'; end if;
  return query
  with c as (select margen_sobreturno as m from agenda_config where id = 1),
  d as (select (desde + g)::date as fecha from generate_series(0, least(greatest(dias, 1), 120) - 1) g),
  s as (
    select distinct ((d.fecha + h.desde) - make_interval(mins => c.m) + make_interval(mins => k * 30)) at time zone 'America/Argentina/Buenos_Aires' as inicio
    from d
    join agenda_horarios h on h.dia = extract(dow from d.fecha)
    cross join c
    cross join lateral generate_series(0, floor((extract(epoch from (h.hasta - h.desde)) / 60 + 2 * c.m - 30) / 30)::int) k
  )
  select s.inicio from s
  where s.inicio > now()
    and not exists (select 1 from turnos t
                    where t.estado not in ('cancelado', 'rechazado')
                      and t.inicio < s.inicio + interval '30 minutes' and t.fin > s.inicio)
  order by s.inicio;
end $$;

-- Completa 'fin' y valida los sobreturnos (30 minutos, dentro de la franja extendida).
create or replace function preparar_turno() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_margen int;
  v_local timestamp := new.inicio at time zone 'America/Argentina/Buenos_Aires';
begin
  new.fin := new.inicio + make_interval(mins => new.duracion);
  if new.sobreturno and (tg_op = 'INSERT' or new.inicio is distinct from old.inicio
                         or new.duracion is distinct from old.duracion or not old.sobreturno) then
    if new.duracion <> 30 then raise exception 'Los sobreturnos duran 30 minutos.'; end if;
    select margen_sobreturno into v_margen from agenda_config where id = 1;
    if not exists (
      select 1 from agenda_horarios h
      where h.dia = extract(dow from v_local)
        and v_local >= (v_local::date + h.desde) - make_interval(mins => v_margen)
        and v_local + interval '30 minutes' <= (v_local::date + h.hasta) + make_interval(mins => v_margen)
    ) then
      raise exception 'El sobreturno tiene que estar dentro del horario de atención, con hasta % minutos antes o después.', v_margen;
    end if;
  end if;
  return new;
end $$;

drop trigger if exists preparar_turno on turnos;
create trigger preparar_turno before insert or update on turnos
  for each row execute function preparar_turno();

create or replace function pedir_turno(p_inicio timestamptz, p_motivo text default null)
returns turnos
language plpgsql security definer set search_path = public as $$
declare
  v_pid uuid := mi_paciente_id();
  v_cfg agenda_config%rowtype;
  v_turno turnos;
begin
  if v_pid is null then
    raise exception 'Tu cuenta todavía no está vinculada a una ficha. Llamanos y lo resolvemos.';
  end if;
  -- Límite contra abusos: con 4 cancelaciones propias en el día (hora argentina), no puede pedir hasta mañana
  if (select count(*) from turnos
      where paciente_id = v_pid
        and cancelado_en >= date_trunc('day', now() at time zone 'America/Argentina/Buenos_Aires') at time zone 'America/Argentina/Buenos_Aires') >= 4 then
    raise exception 'Por actividad sospechosa no podés pedir turnos hasta mañana. Si lo necesitás, escribinos por WhatsApp.';
  end if;
  if exists (select 1 from turnos where paciente_id = v_pid and estado in ('pendiente', 'confirmado') and inicio > now()) then
    raise exception 'Ya pediste un turno. Cancelalo si querés elegir otro horario.';
  end if;
  select * into v_cfg from agenda_config where id = 1;
  if p_inicio not in (select horarios_libres((now() at time zone 'America/Argentina/Buenos_Aires')::date, v_cfg.dias_visibles)) then
    raise exception 'Ese horario ya no está disponible. Elegí otro.';
  end if;
  insert into turnos (paciente_id, inicio, duracion, motivo, estado, creado_por)
  values (v_pid, p_inicio, v_cfg.duracion, coalesce(nullif(trim(p_motivo), ''), 'Consulta'), 'pendiente', 'paciente')
  returning * into v_turno;
  return v_turno;
end $$;

create or replace function cancelar_mi_turno(p_id uuid)
returns turnos
language plpgsql security definer set search_path = public as $$
declare
  v_turno turnos;
  v_horas int;
begin
  select horas_cancelacion into v_horas from agenda_config where id = 1;
  select * into v_turno from turnos where id = p_id and paciente_id = mi_paciente_id();
  if not found then raise exception 'No encontramos ese turno.'; end if;
  if v_turno.estado not in ('pendiente', 'confirmado') then
    raise exception 'Ese turno ya no se puede cancelar.';
  end if;
  -- Un pedido sin confirmar se puede retirar en cualquier momento
  if v_turno.estado = 'confirmado' and v_turno.inicio - now() < make_interval(hours => v_horas) then
    raise exception 'Los turnos se pueden cancelar online hasta % h antes. Escribinos por WhatsApp.', v_horas;
  end if;
  update turnos set estado = 'cancelado', cancelado_en = now(), cancelado_por = 'paciente' where id = p_id returning * into v_turno;
  return v_turno;
end $$;

create or replace function actualizar_mis_datos(p_telefono text, p_email text, p_direccion text)
returns pacientes
language plpgsql security definer set search_path = public as $$
declare v pacientes;
begin
  update pacientes set telefono = p_telefono, email = p_email, direccion = p_direccion
  where usuario_id = auth.uid() returning * into v;
  if not found then raise exception 'Tu cuenta todavía no está vinculada a una ficha.'; end if;
  return v;
end $$;

-- Cuentas de pacientes registradas que todavía no tienen ficha vinculada
create or replace function cuentas_sin_vincular()
returns setof perfiles
language sql stable security definer set search_path = public as $$
  select p.* from perfiles p
  where es_personal() and p.rol = 'paciente'
    and not exists (select 1 from pacientes x where x.usuario_id = p.id)
  order by p.creado_en desc
$$;

-- Completa autor y nombre en odontogramas y evoluciones
create or replace function completar_autor() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.creado_por := auth.uid();
  new.creado_por_nombre := mi_nombre();
  return new;
end $$;

drop trigger if exists autor_odontograma on odontogramas;
create trigger autor_odontograma before insert on odontogramas for each row execute function completar_autor();
drop trigger if exists autor_evolucion on evoluciones;
create trigger autor_evolucion before insert on evoluciones for each row execute function completar_autor();

drop trigger if exists autor_foto_seccion on foto_secciones;
create trigger autor_foto_seccion before insert on foto_secciones for each row execute function completar_autor();
drop trigger if exists autor_foto on fotos;
create trigger autor_foto before insert on fotos for each row execute function completar_autor();

-- Una foto no cambia de paciente (su archivo está en la carpeta del paciente) y solo puede ir a una
-- sección del mismo paciente. Al mover o reordenar, el resto de los datos queda como estaba.
create or replace function validar_foto() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' then
    new.id := old.id;
    new.paciente_id := old.paciente_id;
    new.creado_por := old.creado_por;
    new.creado_por_nombre := old.creado_por_nombre;
    new.creado_en := old.creado_en;
  end if;
  if new.seccion_id is not null and not exists (
    select 1 from foto_secciones s where s.id = new.seccion_id and s.paciente_id = new.paciente_id) then
    raise exception 'Esa sección es de otro paciente.';
  end if;
  return new;
end $$;
revoke execute on function validar_foto() from public, anon, authenticated;
drop trigger if exists validar_foto on fotos;
create trigger validar_foto before insert or update on fotos for each row execute function validar_foto();

create or replace function validar_foto_seccion() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.id := old.id;
  new.paciente_id := old.paciente_id;
  new.creado_por := old.creado_por;
  new.creado_por_nombre := old.creado_por_nombre;
  new.creado_en := old.creado_en;
  return new;
end $$;
revoke execute on function validar_foto_seccion() from public, anon, authenticated;
drop trigger if exists validar_foto_seccion on foto_secciones;
create trigger validar_foto_seccion before update on foto_secciones for each row execute function validar_foto_seccion();

drop trigger if exists autor_plan on planes;
create trigger autor_plan before insert on planes for each row execute function completar_autor();
drop trigger if exists autor_plan_anterior on planes_anteriores;
create trigger autor_plan_anterior before insert on planes_anteriores for each row execute function completar_autor();

-- Evoluciones y planes anteriores editados: no cambian de paciente ni de autor; si cambia el contenido queda
-- "Editado" con fecha y quién (la versión anterior no se guarda).
create or replace function preparar_edicion() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_cambio boolean;
begin
  if tg_table_name = 'evoluciones' then
    if length(trim(new.texto)) = 0 then
      raise exception 'La evolución no puede quedar vacía.';
    end if;
    v_cambio := (new.texto, new.piezas) is distinct from (old.texto, old.piezas);
  else
    v_cambio := (new.titulo, new.contenido) is distinct from (old.titulo, old.contenido);
  end if;
  new.id := old.id;
  new.paciente_id := old.paciente_id;
  new.creado_por := old.creado_por;
  new.creado_por_nombre := old.creado_por_nombre;
  new.creado_en := old.creado_en;
  if v_cambio then
    new.editado_en := now();
    new.editado_por_nombre := mi_nombre();
  else
    new.editado_en := old.editado_en;
    new.editado_por_nombre := old.editado_por_nombre;
  end if;
  return new;
end $$;
revoke execute on function preparar_edicion() from public, anon, authenticated;
drop trigger if exists preparar_edicion on evoluciones;
create trigger preparar_edicion before update on evoluciones for each row execute function preparar_edicion();
drop trigger if exists preparar_edicion on planes_anteriores;
create trigger preparar_edicion before update on planes_anteriores for each row execute function preparar_edicion();

-- Resumen de historia clínica: fecha y autor de la última modificación
create or replace function preparar_historia() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' then
    new.paciente_id := old.paciente_id;
    if new.contenido is not distinct from old.contenido then
      new.actualizado_en := old.actualizado_en;
      new.actualizado_por_nombre := old.actualizado_por_nombre;
      return new;
    end if;
  end if;
  new.actualizado_en := now();
  new.actualizado_por_nombre := mi_nombre();
  return new;
end $$;
revoke execute on function preparar_historia() from public, anon, authenticated;
drop trigger if exists preparar_historia on historias_clinicas;
create trigger preparar_historia before insert or update on historias_clinicas for each row execute function preparar_historia();

-- Planes: la base calcula el total, guarda quién lo modificó y cuándo se aceptó, y no deja borrar un plan
-- que ya se le propuso al paciente (se marca "descartado" y queda en el historial).
create or replace function preparar_plan() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_subtotal numeric;
begin
  if tg_op = 'DELETE' then
    -- Al eliminar el paciente se borra todo lo suyo
    if old.estado <> 'borrador' and exists (select 1 from pacientes where id = old.paciente_id) then
      raise exception 'Un plan que ya se propuso no se borra: marcalo como descartado.';
    end if;
    return old;
  end if;
  -- Cada práctica: cantidad × precio, menos su descuento; después el descuento general (% y/o monto)
  select coalesce(sum(coalesce((i ->> 'cantidad')::numeric, 1) * coalesce((i ->> 'precio')::numeric, 0)
                      * (1 - least(greatest(coalesce((i ->> 'descuento')::numeric, 0), 0), 100) / 100)), 0)
    into v_subtotal from jsonb_array_elements(new.items) i;
  new.total := greatest(round(v_subtotal * (1 - new.descuento / 100) - new.descuento_monto, 2), 0);
  if tg_op = 'UPDATE' then
    new.id := old.id;
    new.paciente_id := old.paciente_id;
    new.creado_por := old.creado_por;
    new.creado_por_nombre := old.creado_por_nombre;
    new.creado_en := old.creado_en;
    new.actualizado_en := now();
    new.actualizado_por_nombre := mi_nombre();
    new.aceptado_en := old.aceptado_en;
  end if;
  if new.estado in ('aceptado', 'en_curso', 'terminado') and new.aceptado_en is null then
    new.aceptado_en := now();
  end if;
  return new;
end $$;
revoke execute on function preparar_plan() from public, anon, authenticated;
drop trigger if exists preparar_plan on planes;
create trigger preparar_plan before insert or update or delete on planes for each row execute function preparar_plan();

-- Precios: quién y cuándo se modificó cada uno
create or replace function preparar_precio() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.servicio := trim(new.servicio);
  if tg_op = 'UPDATE' then
    new.id := old.id;
    new.creado_en := old.creado_en;
    new.actualizado_en := now();
    new.actualizado_por_nombre := mi_nombre();
  end if;
  return new;
end $$;
revoke execute on function preparar_precio() from public, anon, authenticated;
drop trigger if exists preparar_precio on precios;
create trigger preparar_precio before insert or update on precios for each row execute function preparar_precio();

-- Aumento general: suma un porcentaje a todos los precios en pesos que se realizan, redondeando al múltiplo
-- indicado (0 = sin redondeo). Se anota una sola vez en el registro.
create or replace function aumentar_precios(p_porcentaje numeric, p_redondeo int default 0) returns int
language plpgsql security definer set search_path = public as $$
declare
  v_cantidad int;
begin
  if not es_contable() then raise exception 'Solo contabilidad o un admin pueden cambiar precios.'; end if;
  if p_porcentaje is null or p_porcentaje <= -100 or p_porcentaje > 500 then raise exception 'Revisá el porcentaje.'; end if;
  perform set_config('smiles.sin_registro', 'on', true);
  update precios set precio = case when coalesce(p_redondeo, 0) > 0
      then round(precio * (1 + p_porcentaje / 100) / p_redondeo) * p_redondeo
      else round(precio * (1 + p_porcentaje / 100), 2) end
  where activo and moneda = 'ARS' and precio is not null;
  get diagnostics v_cantidad = row_count;
  perform set_config('smiles.sin_registro', 'off', true);
  perform anotar('precios.aumento', null, jsonb_build_object('porcentaje', p_porcentaje, 'redondeo', p_redondeo, 'cantidad', v_cantidad));
  return v_cantidad;
end $$;
revoke execute on function aumentar_precios(numeric, int) from public, anon;
grant execute on function aumentar_precios(numeric, int) to authenticated;

drop trigger if exists autor_pago on pagos;
create trigger autor_pago before insert on pagos for each row execute function completar_autor();

-- Pagos: "paga justo" copia el facturado; al corregir se guarda quién y cuándo, y el resto queda como estaba
create or replace function preparar_pago() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.paga_justo then new.pagado := new.facturado; end if;
  new.comentario := nullif(trim(new.comentario), '');
  if new.comprobante_tipo is null then
    new.comprobante_nombre := null;
    new.comprobante_bytes := null;
  end if;
  if tg_op = 'UPDATE' then
    new.id := old.id;
    new.paciente_id := old.paciente_id;
    new.creado_por := old.creado_por;
    new.creado_por_nombre := old.creado_por_nombre;
    new.creado_en := old.creado_en;
    new.actualizado_en := now();
    new.actualizado_por_nombre := mi_nombre();
  end if;
  return new;
end $$;
revoke execute on function preparar_pago() from public, anon, authenticated;
drop trigger if exists preparar_pago on pagos;
create trigger preparar_pago before insert or update on pagos for each row execute function preparar_pago();

-- Saldo de cada paciente que debe o tiene a favor (para el cartel de la lista de pacientes).
-- Lo ven recepción, odontología y admin; odontología no ve el detalle de los pagos.
create or replace function saldos_pacientes(p_paciente uuid default null)
returns table (paciente_id uuid, facturado numeric, pagado numeric, saldo numeric)
language sql stable security definer set search_path = public as $$
  select g.paciente_id, sum(g.facturado), sum(g.pagado), sum(g.facturado) - sum(g.pagado)
  from pagos g
  where (select es_personal()) and (p_paciente is null or g.paciente_id = p_paciente)
  group by g.paciente_id
  having p_paciente is not null or sum(g.facturado) <> sum(g.pagado)
$$;
revoke execute on function saldos_pacientes(uuid) from public, anon;
grant execute on function saldos_pacientes(uuid) to authenticated;

-- Lista de pagos para contabilidad (y recepción/admin), con nombre y DNI del paciente
-- sin darle a contabilidad acceso a las fichas. Fechas vacías: sin límite.
create or replace function pagos_lista(p_desde date default null, p_hasta date default null)
returns table (id uuid, paciente_id uuid, paciente text, dni text, fecha date, facturado numeric, paga_justo boolean,
               pagado numeric, comentario text, comprobante_tipo text, comprobante_nombre text,
               creado_por_nombre text, creado_en timestamptz, actualizado_en timestamptz, actualizado_por_nombre text)
language sql stable security definer set search_path = public as $$
  select g.id, g.paciente_id, p.apellido || ', ' || p.nombre, p.dni, g.fecha, g.facturado, g.paga_justo, g.pagado,
         g.comentario, g.comprobante_tipo, g.comprobante_nombre, g.creado_por_nombre, g.creado_en,
         g.actualizado_en, g.actualizado_por_nombre
  from pagos g join pacientes p on p.id = g.paciente_id
  where (select mi_rol())::text in ('recepcion', 'admin', 'contabilidad')
    and (p_desde is null or g.fecha >= p_desde) and (p_hasta is null or g.fecha <= p_hasta)
  order by g.fecha desc, g.creado_en desc
$$;
revoke execute on function pagos_lista(date, date) from public, anon;
grant execute on function pagos_lista(date, date) to authenticated;

drop trigger if exists autor_documento on documentos;
create trigger autor_documento before insert on documentos for each row execute function completar_autor();

-- Documentos: el texto no cambia después de generado; al marcar firmado se guarda quién y cuándo.
-- Uno firmado solo lo borra un admin (salvo al eliminar el paciente, que borra todo lo suyo).
create or replace function preparar_documento() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'DELETE' then
    if old.firmado and coalesce(mi_rol()::text, '') <> 'admin' and exists (select 1 from pacientes where id = old.paciente_id) then
      raise exception 'Un documento firmado solo lo puede borrar un admin.';
    end if;
    return old;
  end if;
  if tg_op = 'UPDATE' then
    new.id := old.id;
    new.paciente_id := old.paciente_id;
    new.plantilla_id := old.plantilla_id;
    new.titulo := old.titulo;
    new.contenido := old.contenido;
    new.datos := old.datos;
    new.creado_por := old.creado_por;
    new.creado_por_nombre := old.creado_por_nombre;
    new.creado_en := old.creado_en;
    if new.firmado and not old.firmado then
      new.firmado_en := now();
      new.firmado_por_nombre := mi_nombre();
    elsif new.firmado then
      new.firmado_en := old.firmado_en;
      new.firmado_por_nombre := old.firmado_por_nombre;
    end if;
  end if;
  if not new.firmado then
    new.firmado_en := null;
    new.firmado_por_nombre := null;
  end if;
  if new.archivo_tipo is null then
    new.archivo_nombre := null;
    new.archivo_bytes := null;
  end if;
  return new;
end $$;
revoke execute on function preparar_documento() from public, anon, authenticated;
drop trigger if exists preparar_documento on documentos;
create trigger preparar_documento before insert or update or delete on documentos for each row execute function preparar_documento();

-- Plantillas: quién y cuándo se modificó cada una
create or replace function preparar_plantilla() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.nombre := trim(new.nombre);
  if tg_op = 'UPDATE' then
    new.id := old.id;
    new.creado_en := old.creado_en;
    new.actualizado_en := now();
    new.actualizado_por_nombre := mi_nombre();
  end if;
  return new;
end $$;
revoke execute on function preparar_plantilla() from public, anon, authenticated;
drop trigger if exists preparar_plantilla on plantillas;
create trigger preparar_plantilla before insert or update on plantillas for each row execute function preparar_plantilla();

-- Corregir o borrar un odontograma: solo la última versión del paciente. Al corregir, solo cambian el
-- dibujo y la nota; lo anterior se agrega a "correcciones" con fecha y autor.
create or replace function corregir_odontograma() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  -- Al eliminar el paciente se borran todas sus versiones juntas
  if tg_op = 'DELETE' and not exists (select 1 from pacientes where id = old.paciente_id) then return old; end if;
  if exists (select 1 from odontogramas o where o.paciente_id = old.paciente_id and o.id <> old.id
             and o.creado_en > old.creado_en) then
    raise exception 'Solo se puede % el último registro del odontograma.',
      case tg_op when 'DELETE' then 'borrar' else 'corregir' end;
  end if;
  if tg_op = 'DELETE' then return old; end if;
  new.id := old.id;
  new.paciente_id := old.paciente_id;
  new.creado_por := old.creado_por;
  new.creado_por_nombre := old.creado_por_nombre;
  new.creado_en := old.creado_en;
  new.corregido_en := now();
  new.corregido_por_nombre := mi_nombre();
  new.correcciones := old.correcciones || jsonb_build_array(jsonb_build_object(
    'datos', old.datos, 'nota', old.nota, 'reemplazado_en', now(),
    'por', auth.uid(), 'por_nombre', mi_nombre()));
  return new;
end $$;
revoke execute on function corregir_odontograma() from public, anon, authenticated;

drop trigger if exists corregir_odontograma on odontogramas;
create trigger corregir_odontograma before update or delete on odontogramas
  for each row execute function corregir_odontograma();

-- Eliminar un paciente con todo lo suyo (turnos, odontogramas, historia) y su cuenta de Mi espacio.
-- SOLO PARA LA ETAPA DE PRUEBAS: se quita antes de cargar pacientes reales (ver PENDIENTES.md).
create or replace function eliminar_paciente(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_usuario uuid;
begin
  if mi_rol() is distinct from 'admin' then raise exception 'Solo un admin puede eliminar pacientes.'; end if;
  select usuario_id into v_usuario from pacientes where id = p_id;
  if not found then raise exception 'No encontramos ese paciente.'; end if;
  delete from pacientes where id = p_id;  -- borrar turnos no envía correos (el aviso es solo al crear o cambiar)
  -- La cuenta solo se borra si es de paciente (nunca la de alguien del personal)
  if v_usuario is not null and (select rol from perfiles where id = v_usuario) = 'paciente' then
    delete from auth.users where id = v_usuario;
  end if;
end $$;
revoke execute on function eliminar_paciente(uuid) from public, anon;
grant execute on function eliminar_paciente(uuid) to authenticated;

-- Permisos de ejecución
revoke execute on function horarios_libres(date, int), horarios_sobreturno(date, int), pedir_turno(timestamptz, text), cancelar_mi_turno(uuid),
  actualizar_mis_datos(text, text, text), cuentas_sin_vincular() from public, anon;
grant execute on function horarios_libres(date, int), horarios_sobreturno(date, int), pedir_turno(timestamptz, text), cancelar_mi_turno(uuid),
  actualizar_mis_datos(text, text, text), cuentas_sin_vincular() to authenticated;

-- Funciones internas: los disparadores y auxiliares no se llaman directamente desde la API.
revoke execute on function al_registrarse(), al_confirmar_email(), completar_autor(), proteger_rol(), mi_nombre(),
  preparar_turno(), bloqueado(timestamptz, timestamptz)
  from public, anon, authenticated;
-- Las que usan las reglas de permisos: solo usuarios con sesión.
revoke execute on function mi_rol(), es_personal(), es_clinico(), es_contable(), mi_paciente_id() from public, anon;
grant execute on function mi_rol(), es_personal(), es_clinico(), es_contable(), mi_paciente_id() to authenticated;

-- ---------- Avisos en vivo (Realtime) ----------
-- Las pantallas del personal se actualizan solas cuando cambia un turno.
-- Los avisos respetan las mismas reglas de permisos: el personal recibe todos; un paciente, solo los suyos.
do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'turnos') then
    alter publication supabase_realtime add table turnos;
  end if;
end $$;

-- ---------- Correos automáticos al paciente ----------
-- Cuando un turno se confirma, cambia de horario, lo agenda el personal o lo cancela el consultorio,
-- la base llama al script de Google (google/avisos.gs), que envía el correo desde Gmail.
-- La llamada es asíncrona (pg_net): no demora ni puede impedir el cambio del turno.
-- La dirección del script y la clave secreta se guardan en Vault (avisos_url, avisos_secreto); ver google/LEEME.md.
-- Sin correo en la ficha, o sin esos dos secretos cargados, no se envía nada.
do $$ begin
  create extension if not exists pg_net with schema extensions;
exception when others then
  raise notice 'pg_net no disponible en esta base: los correos automáticos quedan desactivados.';
end $$;

create or replace function avisar_turno() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_tipo text;
  v_anterior timestamptz;
  v_era_pedido boolean := false;
  v_a_pedido boolean := false;
  v_pac pacientes%rowtype;
  v_horas int;
  v_url text;
  v_secreto text;
begin
  if tg_op = 'INSERT' then
    -- Turno dado directamente por el personal
    if new.estado = 'confirmado' and new.creado_por = 'personal' then v_tipo := 'agendado'; end if;
  elsif new.estado = 'confirmado' and old.estado in ('pendiente', 'confirmado') and new.inicio is distinct from old.inicio then
    v_tipo := 'cambio';
    v_anterior := old.inicio;
  elsif new.estado = 'confirmado' and old.estado = 'pendiente' then
    v_tipo := 'confirmado';
  elsif new.estado in ('cancelado', 'rechazado') and old.estado in ('pendiente', 'confirmado') and new.cancelado_en is null then
    -- Lo canceló el personal (cuando cancela el paciente online, cancelar_mi_turno completa cancelado_en).
    -- a_pedido: el paciente lo pidió por WhatsApp o teléfono; si no, lo canceló el consultorio.
    v_tipo := 'cancelado';
    v_era_pedido := old.estado = 'pendiente';
    v_a_pedido := new.cancelado_por is not distinct from 'paciente';
  end if;

  if v_tipo is null or new.inicio < now() then return new; end if;

  select * into v_pac from pacientes where id = new.paciente_id;
  if coalesce(trim(v_pac.email), '') = '' then return new; end if;

  begin
    select decrypted_secret into v_url from vault.decrypted_secrets where name = 'avisos_url';
    select decrypted_secret into v_secreto from vault.decrypted_secrets where name = 'avisos_secreto';
    if v_url is null or v_secreto is null then return new; end if;
    select horas_cancelacion into v_horas from agenda_config where id = 1;

    perform net.http_post(
      url := v_url,
      body := jsonb_build_object(
        'secreto', v_secreto,
        'tipo', v_tipo,
        'email', trim(v_pac.email),
        'nombre', v_pac.nombre,
        'inicio', new.inicio,
        'inicio_anterior', v_anterior,
        'duracion', new.duracion,
        'motivo', new.motivo,
        'era_pedido', v_era_pedido,
        'a_pedido', v_a_pedido,
        'horas_cancelacion', v_horas),
      headers := '{"Content-Type": "application/json"}'::jsonb,
      timeout_milliseconds := 15000);
  exception when others then
    -- Un problema con el aviso nunca debe impedir confirmar, cambiar o cancelar el turno
    raise warning 'No se pudo encolar el correo del turno %: %', new.id, sqlerrm;
  end;
  return new;
end $$;

drop trigger if exists avisar_turno on turnos;
create trigger avisar_turno after insert or update of estado, inicio on turnos
  for each row execute function avisar_turno();

revoke execute on function avisar_turno() from public, anon, authenticated;

-- ---------- Copia de seguridad semanal ----------
-- Una vez por semana la base arma una copia de sus tablas y se la manda al script de Google
-- (google/avisos.gs), que la guarda en Drive. Usa la misma dirección y clave de Vault que los correos.
-- No incluye las cuentas (auth.users): al reconstruir, cada paciente vuelve a crear su cuenta y queda
-- vinculado a su ficha por DNI y correo. Para restaurar: supabase/restaurar.sql.
create or replace function enviar_respaldo() returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_url text;
  v_secreto text;
  v_respaldo jsonb;
begin
  select decrypted_secret into v_url from vault.decrypted_secrets where name = 'avisos_url';
  select decrypted_secret into v_secreto from vault.decrypted_secrets where name = 'avisos_secreto';
  if v_url is null or v_secreto is null then
    raise exception 'Faltan los secretos avisos_url / avisos_secreto en Vault.';
  end if;
  v_respaldo := jsonb_build_object(
    'version', 1,
    'creado', now(),
    'tablas', jsonb_build_object(
      'perfiles',        (select coalesce(jsonb_agg(to_jsonb(x) order by x.id), '[]') from perfiles x),
      'pacientes',       (select coalesce(jsonb_agg(to_jsonb(x) order by x.id), '[]') from pacientes x),
      'antecedentes',    (select coalesce(jsonb_agg(to_jsonb(x) order by x.paciente_id), '[]') from antecedentes x),
      'agenda_config',   (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from agenda_config x),
      'agenda_horarios', (select coalesce(jsonb_agg(to_jsonb(x) order by x.id), '[]') from agenda_horarios x),
      'agenda_bloqueos', (select coalesce(jsonb_agg(to_jsonb(x) order by x.fecha), '[]') from agenda_bloqueos x),
      'turnos',          (select coalesce(jsonb_agg(to_jsonb(x) order by x.inicio), '[]') from turnos x),
      'odontogramas',    (select coalesce(jsonb_agg(to_jsonb(x) order by x.creado_en), '[]') from odontogramas x),
      'evoluciones',     (select coalesce(jsonb_agg(to_jsonb(x) order by x.creado_en), '[]') from evoluciones x),
      -- De las fotos se copia la lista y las secciones; los archivos quedan guardados en Cloudflare R2
      'foto_secciones',  (select coalesce(jsonb_agg(to_jsonb(x) order by x.creado_en), '[]') from foto_secciones x),
      'fotos',           (select coalesce(jsonb_agg(to_jsonb(x) order by x.creado_en), '[]') from fotos x),
      'planes',          (select coalesce(jsonb_agg(to_jsonb(x) order by x.creado_en), '[]') from planes x),
      'planes_anteriores', (select coalesce(jsonb_agg(to_jsonb(x) order by x.creado_en), '[]') from planes_anteriores x),
      'historias_clinicas', (select coalesce(jsonb_agg(to_jsonb(x) order by x.paciente_id), '[]') from historias_clinicas x),
      'precios',         (select coalesce(jsonb_agg(to_jsonb(x) order by x.orden, x.servicio), '[]') from precios x),
      'pagos',           (select coalesce(jsonb_agg(to_jsonb(x) order by x.creado_en), '[]') from pagos x),
      'plantillas',      (select coalesce(jsonb_agg(to_jsonb(x) order by x.orden, x.creado_en), '[]') from plantillas x),
      'documentos',      (select coalesce(jsonb_agg(to_jsonb(x) order by x.creado_en), '[]') from documentos x),
      'registro',        (select coalesce(jsonb_agg(to_jsonb(x) order by x.id), '[]') from registro x)));
  perform anotar('sistema.copia', null, jsonb_build_object('pacientes', jsonb_array_length(v_respaldo -> 'tablas' -> 'pacientes'),
    'turnos', jsonb_array_length(v_respaldo -> 'tablas' -> 'turnos'), 'fotos', jsonb_array_length(v_respaldo -> 'tablas' -> 'fotos')));
  return net.http_post(
    url := v_url,
    body := jsonb_build_object('secreto', v_secreto, 'tipo', 'respaldo', 'respaldo', v_respaldo),
    headers := '{"Content-Type": "application/json"}'::jsonb,
    timeout_milliseconds := 60000);
end $$;
revoke execute on function enviar_respaldo() from public, anon, authenticated;

-- Tarea semanal: domingos a las 3:00 de Argentina (6:00 UTC). Requiere pg_cron (incluido en Supabase).
do $$ begin
  create extension if not exists pg_cron with schema pg_catalog;
  grant usage on schema cron to postgres;
  grant all privileges on all tables in schema cron to postgres;
  perform cron.schedule('respaldo-semanal', '0 6 * * 0', 'select public.enviar_respaldo()');
exception when others then
  raise notice 'pg_cron no disponible en esta base: la copia semanal no queda programada (%).', sqlerrm;
end $$;

-- ---------- Turnos en Google Calendar ----------
-- Copia de una sola dirección: los turnos confirmados (y después atendidos o ausentes) aparecen en el calendario
-- principal de smiles.campana@gmail.com. Cada cambio le avisa al script (google/avisos.gs), que crea, mueve o borra
-- el evento (cada evento lleva el código del turno, así nunca se duplica). Todos los días se le manda además la
-- lista completa de los próximos 60 días para corregir diferencias. Lo que se cambie en Google no vuelve a la app.
-- El evento lleva nombre, motivo y un enlace a la ficha; no lleva teléfono ni datos clínicos.
create or replace function turno_para_calendario(t turnos) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', t.id,
    'mostrar', t.estado in ('confirmado', 'atendido', 'ausente'),
    'estado', t.estado,
    'inicio', t.inicio,
    'fin', t.fin,
    -- (Durante las pruebas el título empezaba con "PRUEBA · "; se quitó al cargar los pacientes reales.)
    'titulo', coalesce((select apellido || ', ' || nombre from pacientes where id = t.paciente_id), 'Paciente')
              || coalesce(' · ' || nullif(trim(t.motivo), ''), ''),
    'sobreturno', t.sobreturno,
    'paciente_id', t.paciente_id)
$$;
revoke execute on function turno_para_calendario(turnos) from public, anon, authenticated;

create or replace function calendario_turno() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_antes boolean := tg_op <> 'INSERT' and old.estado in ('confirmado', 'atendido', 'ausente');
  v_ahora boolean := tg_op <> 'DELETE' and new.estado in ('confirmado', 'atendido', 'ausente');
  v_turno jsonb;
  v_url text;
  v_secreto text;
begin
  -- Solo si el turno está o estaba en el calendario, y cambió algo que se ve en el evento
  if not (v_antes or v_ahora) then return null; end if;
  if tg_op = 'UPDATE' and (new.estado, new.inicio, new.fin, new.motivo, new.sobreturno, new.paciente_id)
     is not distinct from (old.estado, old.inicio, old.fin, old.motivo, old.sobreturno, old.paciente_id) then
    return null;
  end if;
  v_turno := case when v_ahora then turno_para_calendario(new) else jsonb_build_object('id', old.id, 'mostrar', false) end;
  begin
    select decrypted_secret into v_url from vault.decrypted_secrets where name = 'avisos_url';
    select decrypted_secret into v_secreto from vault.decrypted_secrets where name = 'avisos_secreto';
    if v_url is null or v_secreto is null then return null; end if;
    perform net.http_post(
      url := v_url,
      body := jsonb_build_object('secreto', v_secreto, 'tipo', 'calendario', 'turno', v_turno),
      headers := '{"Content-Type": "application/json"}'::jsonb,
      timeout_milliseconds := 15000);
  exception when others then
    -- Un problema con el calendario nunca debe impedir dar, cambiar o cancelar un turno (lo corrige el repaso diario)
    raise warning 'No se pudo avisar al calendario el turno %: %', coalesce(new.id, old.id), sqlerrm;
  end;
  return null;
end $$;
revoke execute on function calendario_turno() from public, anon, authenticated;
drop trigger if exists calendario_turno on turnos;
create trigger calendario_turno after insert or update or delete on turnos
  for each row execute function calendario_turno();

-- Lista completa para el repaso diario (y la carga inicial): turnos que se muestran entre ayer y dentro de p_dias.
create or replace function sincronizar_calendario(p_dias int default 60) returns bigint
language plpgsql security definer set search_path = public as $$
declare
  v_url text;
  v_secreto text;
  v_desde timestamptz := date_trunc('day', now()) - interval '1 day';
  v_hasta timestamptz := date_trunc('day', now()) + make_interval(days => p_dias);
begin
  select decrypted_secret into v_url from vault.decrypted_secrets where name = 'avisos_url';
  select decrypted_secret into v_secreto from vault.decrypted_secrets where name = 'avisos_secreto';
  if v_url is null or v_secreto is null then
    raise exception 'Faltan los secretos avisos_url / avisos_secreto en Vault.';
  end if;
  return net.http_post(
    url := v_url,
    body := jsonb_build_object('secreto', v_secreto, 'tipo', 'calendario_completo', 'desde', v_desde, 'hasta', v_hasta,
      'turnos', (select coalesce(jsonb_agg(turno_para_calendario(t) order by t.inicio), '[]') from turnos t
                 where t.estado in ('confirmado', 'atendido', 'ausente') and t.fin > v_desde and t.inicio < v_hasta)),
    headers := '{"Content-Type": "application/json"}'::jsonb,
    timeout_milliseconds := 60000);
end $$;
revoke execute on function sincronizar_calendario(int) from public, anon, authenticated;

-- Repaso diario: a las 3:23 de Argentina (6:23 UTC). Se programó al cargar los pacientes reales.
do $$ begin
  perform cron.schedule('calendario-diario', '23 6 * * *', 'select public.sincronizar_calendario()');
exception when others then
  raise notice 'pg_cron no disponible en esta base: el repaso diario del calendario no queda programado (%).', sqlerrm;
end $$;

-- ---------- Registro de acciones (trazabilidad) ----------
-- La base anota sola cada acción importante: quién, cuándo, qué y sobre qué paciente. Lo ve solo el admin
-- (Panel de control) y nadie puede modificarlo ni borrarlo desde la app. Guarda qué cambió, no el contenido
-- clínico (por ejemplo, "corrigió el odontograma", no el dibujo). No tiene vínculo con la ficha, así que
-- queda aunque el paciente se elimine.
create table if not exists registro (
  id               bigint generated always as identity primary key,
  creado_en        timestamptz not null default now(),
  usuario_id       uuid,          -- quién (vacío = el sistema: tareas programadas, restauraciones)
  usuario_nombre   text,
  usuario_rol      text,
  accion           text not null, -- por ejemplo 'turno.confirmado', 'foto.subida'
  paciente_id      uuid,
  paciente_nombre  text,
  detalle          jsonb not null default '{}'
);
create index if not exists registro_fecha on registro (creado_en desc);
create index if not exists registro_paciente on registro (paciente_id, creado_en desc);
create index if not exists registro_usuario on registro (usuario_id, creado_en desc);
create index if not exists registro_accion on registro (accion, creado_en desc);
alter table registro enable row level security;
create policy "admin ve el registro" on registro for select to authenticated
  using ((select mi_rol()) = 'admin');

-- Anota una acción con el usuario actual. La usan los disparadores de abajo y algunas funciones.
create or replace function anotar(p_accion text, p_paciente uuid default null, p_detalle jsonb default '{}',
                                  p_paciente_nombre text default null)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_perfil perfiles%rowtype;
begin
  -- Restauraciones de copias: se anota una sola vez, no fila por fila
  if current_setting('smiles.sin_registro', true) = 'on' then return; end if;
  select * into v_perfil from perfiles where id = auth.uid();
  insert into registro (usuario_id, usuario_nombre, usuario_rol, accion, paciente_id, paciente_nombre, detalle)
  values (auth.uid(),
          coalesce(nullif(trim(coalesce(v_perfil.nombre, '') || ' ' || coalesce(v_perfil.apellido, '')), ''), v_perfil.email,
                   case when auth.uid() is null then 'Sistema' end),
          v_perfil.rol::text, p_accion, p_paciente,
          coalesce(p_paciente_nombre, (select apellido || ', ' || nombre from pacientes where id = p_paciente)),
          coalesce(p_detalle, '{}'));
end $$;
revoke execute on function anotar(text, uuid, jsonb, text) from public, anon, authenticated;

-- El registro no se modifica ni se borra (salvo desde el SQL Editor de Supabase, con permisos de dueño)
create or replace function registro_inmutable() returns trigger language plpgsql set search_path = public as $$
begin
  raise exception 'El registro de acciones no se puede modificar.';
end $$;
drop trigger if exists registro_inmutable on registro;
create trigger registro_inmutable before update or delete on registro
  for each row when (current_user not in ('postgres', 'supabase_admin')) execute function registro_inmutable();

create or replace function registrar_cambio() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  r record := case when tg_op = 'DELETE' then old else new end;
  v_pac uuid := (to_jsonb(r) ->> 'paciente_id')::uuid;  -- vacío en las tablas que no son de un paciente
  v_campos text[];
  v_titulo text;
begin
  -- Al eliminar un paciente se borra todo lo suyo: alcanza con anotar la eliminación de la ficha
  if tg_op = 'DELETE' and v_pac is not null and not exists (select 1 from pacientes where id = v_pac) then
    return old;
  end if;

  case tg_table_name
  when 'turnos' then
    if tg_op = 'INSERT' then
      perform anotar(case when new.creado_por = 'paciente' then 'turno.pedido' else 'turno.dado' end, v_pac,
        jsonb_build_object('inicio', new.inicio, 'sobreturno', new.sobreturno, 'motivo', new.motivo));
    elsif tg_op = 'UPDATE' then
      if new.inicio is distinct from old.inicio then
        perform anotar('turno.cambiado', v_pac, jsonb_build_object('de', old.inicio, 'a', new.inicio, 'estado', new.estado));
      end if;
      if new.estado is distinct from old.estado then
        perform anotar('turno.' || new.estado, v_pac, jsonb_build_object('inicio', new.inicio, 'antes', old.estado,
          'cancelado_por', new.cancelado_por, 'online', new.cancelado_en is not null and old.cancelado_en is null));
      end if;
      if new.cambio_ofrecido_en is not null and old.cambio_ofrecido_en is null then
        perform anotar('turno.cambio_ofrecido', v_pac, jsonb_build_object('inicio', new.inicio));
      end if;
    else
      perform anotar('turno.borrado', v_pac, jsonb_build_object('inicio', old.inicio, 'estado', old.estado));
    end if;

  when 'pacientes' then
    if tg_op = 'INSERT' then
      perform anotar('paciente.creado', new.id, jsonb_build_object('dni', new.dni,
        'desde', case when new.usuario_id is not null then 'registro online' else 'personal' end));
    elsif tg_op = 'UPDATE' then
      if new.usuario_id is distinct from old.usuario_id then
        perform anotar(case when new.usuario_id is null then 'paciente.cuenta_desvinculada' else 'paciente.cuenta_vinculada' end,
          new.id, jsonb_build_object('cuenta', (select email from perfiles where id = coalesce(new.usuario_id, old.usuario_id))));
      end if;
      -- Solo los nombres de los campos cambiados, no los valores
      select array_agg(k order by k) into v_campos
      from jsonb_each(to_jsonb(new)) n(k, v)
      where k not in ('usuario_id', 'creado_en') and v is distinct from to_jsonb(old) -> k;
      if v_campos is not null then
        perform anotar('paciente.editado', new.id, jsonb_build_object('campos', v_campos));
      end if;
    else
      perform anotar('paciente.eliminado', old.id, jsonb_build_object('dni', old.dni), old.apellido || ', ' || old.nombre);
    end if;

  when 'antecedentes' then
    if tg_op <> 'DELETE' and (tg_op = 'INSERT' or new.texto is distinct from old.texto) then
      perform anotar('antecedentes.actualizados', v_pac);
    end if;

  when 'odontogramas' then
    perform anotar(case tg_op when 'INSERT' then 'odontograma.registrado' when 'UPDATE' then 'odontograma.corregido'
                   else 'odontograma.borrado' end, v_pac,
      jsonb_build_object('registro_del', r.creado_en, 'nota', r.nota));

  when 'evoluciones' then
    if tg_op = 'INSERT' then
      perform anotar('evolucion.registrada', v_pac, jsonb_build_object('piezas', new.piezas));
    elsif tg_op = 'UPDATE' and (new.texto, new.piezas) is distinct from (old.texto, old.piezas) then
      perform anotar('evolucion.editada', v_pac, jsonb_build_object('del', new.creado_en));
    end if;

  when 'historias_clinicas' then
    if tg_op = 'INSERT' or new.contenido is distinct from old.contenido then
      perform anotar('historia.editada', v_pac);
    end if;
    if tg_op <> 'DELETE' and new.visible_paciente is distinct from (case when tg_op = 'UPDATE' then old.visible_paciente else false end) then
      perform anotar(case when new.visible_paciente then 'historia.visible' else 'historia.oculta' end, v_pac);
    end if;

  when 'planes_anteriores' then
    if tg_op = 'INSERT' then
      perform anotar('plan_anterior.subido', v_pac, jsonb_build_object('titulo', new.titulo, 'archivo', new.archivo_nombre));
    elsif tg_op = 'UPDATE' then
      if (new.titulo, new.contenido) is distinct from (old.titulo, old.contenido) then
        perform anotar('plan_anterior.editado', v_pac, jsonb_build_object('titulo', new.titulo));
      end if;
      if new.visible_paciente is distinct from old.visible_paciente then
        perform anotar(case when new.visible_paciente then 'plan_anterior.visible' else 'plan_anterior.oculto' end, v_pac,
          jsonb_build_object('titulo', new.titulo));
      end if;
    else
      perform anotar('plan_anterior.borrado', v_pac, jsonb_build_object('titulo', old.titulo));
    end if;

  when 'foto_secciones' then
    if tg_op = 'INSERT' then
      perform anotar('fotos.seccion_creada', v_pac, jsonb_build_object('titulo', new.titulo));
    elsif tg_op = 'UPDATE' then
      if new.titulo is distinct from old.titulo then
        perform anotar('fotos.seccion_renombrada', v_pac, jsonb_build_object('de', old.titulo, 'a', new.titulo));
      end if;  -- reordenar no se anota
    else
      perform anotar('fotos.seccion_borrada', v_pac, jsonb_build_object('titulo', old.titulo));
    end if;

  when 'fotos' then
    select titulo into v_titulo from foto_secciones where id = r.seccion_id;
    if tg_op = 'INSERT' then
      perform anotar('foto.subida', v_pac, jsonb_build_object('seccion', v_titulo));
    elsif tg_op = 'UPDATE' then
      if new.seccion_id is distinct from old.seccion_id then
        perform anotar('foto.movida', v_pac, jsonb_build_object(
          'de', (select titulo from foto_secciones where id = old.seccion_id), 'a', v_titulo));
      end if;  -- reordenar no se anota
      if new.visible_paciente is distinct from old.visible_paciente then
        perform anotar(case when new.visible_paciente then 'foto.visible' else 'foto.oculta' end, v_pac,
          jsonb_build_object('seccion', v_titulo));
      end if;
    else
      perform anotar('foto.borrada', v_pac, jsonb_build_object('seccion', v_titulo));
    end if;

  when 'perfiles' then
    if tg_op = 'INSERT' then
      perform anotar('usuario.registrado', null, jsonb_build_object('cuenta', new.email));
    elsif tg_op = 'UPDATE' and new.rol is distinct from old.rol then
      perform anotar('usuario.rol', null, jsonb_build_object('cuenta', new.email, 'de', old.rol, 'a', new.rol));
    elsif tg_op = 'DELETE' then
      perform anotar('usuario.cuenta_borrada', null, jsonb_build_object('cuenta', old.email, 'rol', old.rol));
    end if;

  when 'planes' then
    if tg_op = 'INSERT' then
      perform anotar('plan.creado', v_pac, jsonb_build_object('titulo', new.titulo, 'total', new.total, 'estado', new.estado));
    elsif tg_op = 'UPDATE' then
      if new.estado is distinct from old.estado then
        perform anotar('plan.estado', v_pac, jsonb_build_object('titulo', new.titulo, 'de', old.estado, 'a', new.estado));
      end if;
      if (new.items, new.descuento, new.descuento_monto, new.titulo, new.forma_pago, new.notas, new.validez)
         is distinct from (old.items, old.descuento, old.descuento_monto, old.titulo, old.forma_pago, old.notas, old.validez) then
        perform anotar('plan.editado', v_pac, jsonb_build_object('titulo', new.titulo, 'total', new.total, 'total_antes', old.total));
      end if;
    else
      perform anotar('plan.borrado', v_pac, jsonb_build_object('titulo', old.titulo));
    end if;

  when 'precios' then
    if tg_op = 'INSERT' then
      perform anotar('precio.creado', null, jsonb_build_object('servicio', new.servicio, 'precio', new.precio, 'moneda', new.moneda));
    elsif tg_op = 'UPDATE' then
      if (new.precio, new.moneda) is distinct from (old.precio, old.moneda) then
        perform anotar('precio.cambiado', null, jsonb_build_object('servicio', new.servicio, 'de', old.precio, 'a', new.precio,
          'moneda', new.moneda, 'moneda_antes', old.moneda));
      end if;
      if (new.servicio, new.nota, new.activo) is distinct from (old.servicio, old.nota, old.activo) then
        perform anotar('precio.editado', null, jsonb_build_object('servicio', new.servicio, 'servicio_antes', old.servicio,
          'activo', new.activo, 'activo_antes', old.activo));
      end if;
    else
      perform anotar('precio.borrado', null, jsonb_build_object('servicio', old.servicio, 'precio', old.precio));
    end if;

  when 'pagos' then
    if tg_op = 'INSERT' then
      perform anotar('pago.cargado', v_pac, jsonb_build_object('fecha', new.fecha, 'facturado', new.facturado, 'pagado', new.pagado,
        'comprobante', new.comprobante_tipo is not null));
    elsif tg_op = 'UPDATE' then
      if (new.fecha, new.facturado, new.pagado, new.comentario) is distinct from (old.fecha, old.facturado, old.pagado, old.comentario) then
        perform anotar('pago.corregido', v_pac, jsonb_build_object('fecha', new.fecha, 'fecha_antes', old.fecha,
          'facturado', new.facturado, 'facturado_antes', old.facturado, 'pagado', new.pagado, 'pagado_antes', old.pagado,
          'comentario', new.comentario is distinct from old.comentario));
      end if;
      if (new.comprobante_tipo, new.comprobante_bytes, new.comprobante_nombre)
         is distinct from (old.comprobante_tipo, old.comprobante_bytes, old.comprobante_nombre) then
        perform anotar(case when new.comprobante_tipo is null then 'pago.comprobante_quitado' else 'pago.comprobante' end,
          v_pac, jsonb_build_object('fecha', new.fecha, 'archivo', coalesce(new.comprobante_nombre, old.comprobante_nombre)));
      end if;
    else
      perform anotar('pago.borrado', v_pac, jsonb_build_object('fecha', old.fecha, 'facturado', old.facturado, 'pagado', old.pagado));
    end if;

  when 'plantillas' then
    if tg_op = 'INSERT' then
      perform anotar('plantilla.creada', null, jsonb_build_object('nombre', new.nombre));
    elsif tg_op = 'UPDATE' then
      if (new.nombre, new.contenido, new.activa) is distinct from (old.nombre, old.contenido, old.activa) then
        perform anotar('plantilla.editada', null, jsonb_build_object('nombre', new.nombre, 'nombre_antes', old.nombre,
          'texto', new.contenido is distinct from old.contenido, 'activa', new.activa, 'activa_antes', old.activa));
      end if;
    else
      perform anotar('plantilla.borrada', null, jsonb_build_object('nombre', old.nombre));
    end if;

  when 'documentos' then
    if tg_op = 'INSERT' then
      perform anotar('documento.creado', v_pac, jsonb_build_object('titulo', new.titulo));
    elsif tg_op = 'UPDATE' then
      if new.firmado is distinct from old.firmado then
        perform anotar(case when new.firmado then 'documento.firmado' else 'documento.sin_firma' end, v_pac, jsonb_build_object('titulo', new.titulo));
      end if;
      if (new.archivo_tipo, new.archivo_bytes, new.archivo_nombre) is distinct from (old.archivo_tipo, old.archivo_bytes, old.archivo_nombre) then
        perform anotar(case when new.archivo_tipo is null then 'documento.archivo_quitado' else 'documento.archivo' end, v_pac,
          jsonb_build_object('titulo', new.titulo, 'archivo', coalesce(new.archivo_nombre, old.archivo_nombre)));
      end if;
    else
      perform anotar('documento.borrado', v_pac, jsonb_build_object('titulo', old.titulo, 'firmado', old.firmado));
    end if;

  when 'agenda_config' then
    select array_agg(k order by k) into v_campos
    from jsonb_each(to_jsonb(new)) n(k, v) where v is distinct from to_jsonb(old) -> k;
    if v_campos is not null then
      perform anotar('agenda.configuracion', null, jsonb_build_object('campos', v_campos,
        'antes', to_jsonb(old) - 'id', 'ahora', to_jsonb(new) - 'id'));
    end if;

  when 'agenda_bloqueos' then
    perform anotar(case tg_op when 'INSERT' then 'agenda.bloqueo_agregado' when 'DELETE' then 'agenda.bloqueo_quitado'
                   else 'agenda.bloqueo_modificado' end, null,
      jsonb_build_object('fecha', r.fecha, 'hasta_fecha', r.hasta_fecha, 'desde', r.hora_desde, 'hasta', r.hora_hasta,
                         'repetir', r.repetir, 'motivo', r.motivo));
  end case;
  return r;
end $$;
revoke execute on function registrar_cambio() from public, anon, authenticated;

do $$
declare t text;
begin
  foreach t in array array['turnos', 'pacientes', 'antecedentes', 'odontogramas', 'evoluciones', 'foto_secciones',
                           'fotos', 'perfiles', 'agenda_config', 'agenda_bloqueos', 'planes', 'precios', 'pagos', 'plantillas', 'documentos',
                           'planes_anteriores', 'historias_clinicas'] loop
    execute format('drop trigger if exists registrar on %I', t);
    execute format('create trigger registrar after insert or update or delete on %I for each row execute function registrar_cambio()', t);
  end loop;
end $$;

-- Horarios de atención: se guardan todos juntos (se borran y se cargan de nuevo); se anota una vez por guardado
create or replace function registrar_horarios() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform anotar('agenda.horarios', null, jsonb_build_object('franjas',
    (select coalesce(jsonb_agg(jsonb_build_object('dia', dia, 'desde', desde, 'hasta', hasta)
       order by dia, desde), '[]') from agenda_horarios)));
  return null;
end $$;
revoke execute on function registrar_horarios() from public, anon, authenticated;
drop trigger if exists registrar on agenda_horarios;
create trigger registrar after insert on agenda_horarios for each statement execute function registrar_horarios();

-- Resumen para el Panel de control (solo admin)
create or replace function resumen_panel() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  v_semana_desde timestamptz := date_trunc('week', now() at time zone 'America/Argentina/Buenos_Aires') at time zone 'America/Argentina/Buenos_Aires';
begin
  if mi_rol() is distinct from 'admin' then raise exception 'Solo un admin puede ver el panel.'; end if;
  return jsonb_build_object(
    'turnos_semana', (select count(*) from turnos where estado in ('confirmado', 'atendido', 'ausente')
                        and inicio >= v_semana_desde and inicio < v_semana_desde + interval '7 days'),
    'pendientes', (select count(*) from turnos where estado = 'pendiente' and inicio > now()),
    'pacientes', (select count(*) from pacientes),
    'pacientes_nuevos', (select count(*) from pacientes where creado_en > now() - interval '30 days'),
    'con_cuenta', (select count(*) from pacientes where usuario_id is not null),
    'fotos', (select count(*) from fotos),
    'fotos_bytes', (select coalesce(sum(bytes), 0) from fotos),
    'personal', (select jsonb_object_agg(rol, n) from (select rol, count(*) n from perfiles where rol <> 'paciente' group by rol) x),
    'cuentas_sin_vincular', (select count(*) from perfiles p where rol = 'paciente'
                               and not exists (select 1 from pacientes where usuario_id = p.id)),
    'ultima_copia', (select max(creado_en) from registro where accion = 'sistema.copia'),
    'acciones_hoy', (select count(*) from registro where creado_en >= date_trunc('day', now() at time zone 'America/Argentina/Buenos_Aires') at time zone 'America/Argentina/Buenos_Aires'));
end $$;
revoke execute on function resumen_panel() from public, anon;
grant execute on function resumen_panel() to authenticated;

-- ---------- Ventana de mantenimiento ----------
-- Una sola fila. Si está activa, smilescampana.com.ar (y www) muestran a todos la página de mantenimiento
-- (lo decide el Worker, que consulta esta tabla cada 30 segundos). El personal sigue entrando por
-- smiles-campana.emiliobrescasin.workers.dev; un paciente que ingrese por ahí ve el mismo aviso.
-- La lee cualquiera (también sin sesión); la cambia solo el admin, desde el Panel de control.
create table if not exists sitio (
  id                      int primary key default 1 check (id = 1),
  mantenimiento           boolean not null default false,
  actualizado_en          timestamptz not null default now(),
  actualizado_por_nombre  text
);
insert into sitio (id) values (1) on conflict (id) do nothing;
alter table sitio enable row level security;
create policy "todos ven el estado del sitio" on sitio for select to anon, authenticated using (true);
create policy "admin cambia el estado del sitio" on sitio for update to authenticated
  using ((select mi_rol()) = 'admin') with check ((select mi_rol()) = 'admin');

create or replace function preparar_sitio() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_when = 'BEFORE' then
    new.id := 1;
    new.actualizado_en := now();
    new.actualizado_por_nombre := coalesce(nullif(mi_nombre(), ''), (select email from perfiles where id = auth.uid()));
    return new;
  end if;
  if new.mantenimiento is distinct from old.mantenimiento then
    perform anotar(case when new.mantenimiento then 'sistema.mantenimiento_on' else 'sistema.mantenimiento_off' end);
  end if;
  return null;
end $$;
revoke execute on function preparar_sitio() from public, anon, authenticated;
drop trigger if exists preparar on sitio;
create trigger preparar before update on sitio for each row execute function preparar_sitio();
drop trigger if exists registrar on sitio;
create trigger registrar after update on sitio for each row execute function preparar_sitio();
