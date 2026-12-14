-- Fiesta fin de año 2026. Premios asignados con revelación explícita.
-- Requiere las tablas y funciones del sorteo ya instaladas.

create schema if not exists fiesta_privado;
revoke all on schema fiesta_privado from public, anon, authenticated;

create table if not exists fiesta_privado.premios_asignados (
  premio_id integer primary key,
  identificacion text not null unique
);

-- La limpieza del evento trunca premios y registros. La reserva no agrega
-- una clave foránea que impida esa operación.
alter table fiesta_privado.premios_asignados enable row level security;
revoke all on table fiesta_privado.premios_asignados from public, anon, authenticated;

alter table public.ganadores
  add column if not exists metodo text not null default 'azar'
    check (metodo in ('azar', 'asignado'));

create or replace function fiesta_privado.limpiar_premios_asignados()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'TRUNCATE' then
    delete from fiesta_privado.premios_asignados;
  else
    delete from fiesta_privado.premios_asignados where premio_id = old.id;
  end if;
  return null;
end;
$$;

revoke all on function fiesta_privado.limpiar_premios_asignados() from public, anon, authenticated;

create or replace trigger limpiar_asignacion_al_borrar_premio
  after delete on public.premios
  for each row execute function fiesta_privado.limpiar_premios_asignados();

create or replace trigger limpiar_asignaciones_al_truncar_premios
  after truncate on public.premios
  for each statement execute function fiesta_privado.limpiar_premios_asignados();

create or replace function fiesta_privado.validar_ganador()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_identificacion text;
begin
  perform pg_catalog.pg_advisory_xact_lock(205721106, 10);

  select a.identificacion into v_identificacion
  from fiesta_privado.premios_asignados a
  where a.premio_id = new.premio_id;

  if new.metodo = 'asignado' then
    if not found then
      raise exception 'Este premio no tiene una asignación.';
    end if;

    perform 1 from public.registros r
    where r.numero = new.numero and r.identificacion = v_identificacion
      and r.autoriza_datos and r.asistio
    for share;
    if not found then
      raise exception 'El número no corresponde a la persona asignada con registro autorizado y asistencia confirmada.';
    end if;
  elsif new.metodo = 'azar' then
    if found then
      raise exception 'Este premio está asignado. Use la opción para revelarlo.';
    end if;

    if exists (
      select 1 from fiesta_privado.premios_asignados a
      join public.registros r using (identificacion)
      where r.numero = new.numero
    ) then
      raise exception 'La persona ya tiene un premio asignado.';
    end if;
  end if;

  return new;
end;
$$;

revoke all on function fiesta_privado.validar_ganador() from public, anon, authenticated;

create or replace trigger validar_ganador_asignado
  before insert or update of premio_id, numero, metodo on public.ganadores
  for each row execute function fiesta_privado.validar_ganador();

create or replace function public.configurar_premio_asignado(
  p_premio_id integer,
  p_identificacion text
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_identificacion text := regexp_replace(upper(coalesce(p_identificacion, '')), '[^0-9A-Z]', '', 'g');
begin
  if auth.uid() is null or not public.es_admin() then
    raise exception 'No autorizado';
  end if;

  -- Las asignaciones, revelaciones y sorteos comparten un bloqueo de transacción.
  perform pg_catalog.pg_advisory_xact_lock(205721106, 10);

  perform 1 from public.premios where id = p_premio_id for key share;
  if not found then
    raise exception 'El premio no existe.';
  end if;

  if exists (select 1 from public.ganadores where premio_id = p_premio_id) then
    raise exception 'Este premio ya tiene ganador.';
  end if;

  if not exists (select 1 from public.nomina where identificacion = v_identificacion) then
    raise exception 'La identificación no aparece en la nómina.';
  end if;

  if exists (
    select 1 from public.ganadores g
    join public.registros r on r.numero = g.numero
    where r.identificacion = v_identificacion
  ) then
    raise exception 'La persona ya recibió un premio.';
  end if;

  if exists (
    select 1 from fiesta_privado.premios_asignados
    where identificacion = v_identificacion and premio_id <> p_premio_id
  ) then
    raise exception 'La persona ya tiene otro premio asignado.';
  end if;

  insert into fiesta_privado.premios_asignados (premio_id, identificacion)
  values (p_premio_id, v_identificacion)
  on conflict (premio_id) do update set identificacion = excluded.identificacion;
end;
$$;

create or replace function public.listar_premios_asignados()
returns json
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null or not public.es_admin() then
    raise exception 'No autorizado';
  end if;

  return (
    select coalesce(json_agg(json_build_object(
      'premio_id', a.premio_id,
      'numero_reservado', r.numero,
      'listo', r.autoriza_datos is true and r.asistio is true
        and gp.premio_id is null and gr.numero is null
    ) order by a.premio_id), '[]'::json)
    from fiesta_privado.premios_asignados a
    join public.premios p on p.id = a.premio_id
    left join public.registros r on r.identificacion = a.identificacion
    left join public.ganadores gp on gp.premio_id = p.id
    left join public.ganadores gr on gr.numero = r.numero
  );
end;
$$;

create or replace function public.revelar_premio_asignado(p_premio_id integer)
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_identificacion text;
  v_registro public.registros%rowtype;
begin
  if auth.uid() is null or not public.es_admin() then
    raise exception 'No autorizado';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(205721106, 10);

  select a.identificacion into v_identificacion
  from fiesta_privado.premios_asignados a
  join public.premios p on p.id = a.premio_id
  where p.id = p_premio_id
  for key share of p;
  if not found then
    raise exception 'Este premio no tiene una asignación.';
  end if;

  if exists (select 1 from public.ganadores where premio_id = p_premio_id) then
    raise exception 'Este premio ya tiene ganador.';
  end if;

  select r.* into v_registro
  from public.registros r
  where r.identificacion = v_identificacion
  for share;
  if not found or not v_registro.autoriza_datos then
    raise exception 'La persona asignada todavía no tiene un registro autorizado.';
  end if;

  if not v_registro.asistio then
    raise exception 'La persona asignada todavía no tiene asistencia confirmada.';
  end if;

  if exists (select 1 from public.ganadores where numero = v_registro.numero) then
    raise exception 'La persona ya recibió un premio.';
  end if;

  insert into public.ganadores (premio_id, numero, metodo)
  values (p_premio_id, v_registro.numero, 'asignado');

  return (
    select json_build_object(
      'numero',        v.numero,
      'nombres',       v.nombres,
      'apellidos',     v.apellidos,
      'empresa',       v.empresa,
      'cargo',         v.cargo,
      'tipo_personal', v.tipo_personal,
      'rango',         v.rango_nombre)
    from public.v_participantes v
    where v.numero = v_registro.numero
  );
end;
$$;

-- Conserva el algoritmo de sortear y protege las reservas. La función
-- sortear_nuevo ya llama a sortear dentro de su propia transacción.
create or replace function public.sortear(p_premio_id integer)
returns json
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_premio public.premios%rowtype;
  v_numero integer;
begin
  if not public.es_admin() then
    raise exception 'No autorizado';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(205721106, 10);

  select * into v_premio from public.premios where id = p_premio_id;
  if not found then
    raise exception 'El sorteo no existe.';
  end if;

  if exists (select 1 from fiesta_privado.premios_asignados where premio_id = p_premio_id) then
    raise exception 'Este premio está asignado. Use la opción para revelarlo.';
  end if;

  if exists (select 1 from public.ganadores where premio_id = p_premio_id) then
    raise exception 'Este sorteo ya tiene ganador.';
  end if;

  select r.numero into v_numero
  from public.registros r
  join public.nomina n using (identificacion)
  where r.asistio
    and not exists (select 1 from public.ganadores g where g.numero = r.numero)
    and not exists (
      select 1 from fiesta_privado.premios_asignados a where a.identificacion = r.identificacion
    )
    and (v_premio.tipo_personal is null
         or n.tipo_personal = v_premio.tipo_personal)
    and (v_premio.rangos is null
         or cardinality(v_premio.rangos) = 0
         or public.rango_antiguedad(public.meses_antiguedad(n.fecha_vinculacion)) = any (v_premio.rangos))
  order by random()
  limit 1;

  if v_numero is null then
    raise exception 'No hay asistentes disponibles con esos filtros.';
  end if;

  insert into public.ganadores (premio_id, numero) values (p_premio_id, v_numero);

  return (
    select json_build_object(
      'numero',        v.numero,
      'nombres',       v.nombres,
      'apellidos',     v.apellidos,
      'empresa',       v.empresa,
      'cargo',         v.cargo,
      'tipo_personal', v.tipo_personal,
      'rango',         v.rango_nombre)
    from public.v_participantes v
    where v.numero = v_numero
  );
end;
$$;

revoke all on function public.configurar_premio_asignado(integer, text) from public, anon, authenticated;
revoke all on function public.listar_premios_asignados() from public, anon, authenticated;
revoke all on function public.revelar_premio_asignado(integer) from public, anon, authenticated;
revoke all on function public.sortear(integer) from public, anon, authenticated;
grant execute on function public.configurar_premio_asignado(integer, text) to authenticated;
grant execute on function public.listar_premios_asignados() to authenticated;
grant execute on function public.revelar_premio_asignado(integer) to authenticated;
grant execute on function public.sortear(integer) to authenticated;

notify pgrst, 'reload schema';
