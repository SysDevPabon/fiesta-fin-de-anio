-- Entrega directa de un premio asignado a una persona de la nómina.
-- Requiere 10_premios_asignados.sql.

alter table fiesta_privado.premios_asignados
  add column if not exists sin_inscripcion boolean not null default false,
  add column if not exists resultado jsonb check (resultado is null or sin_inscripcion);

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
    if exists (
      select 1 from fiesta_privado.premios_asignados
      where premio_id = old.id and resultado is not null
    ) then
      raise exception 'No se puede eliminar un premio cuya entrega directa ya fue revelada.';
    end if;
    delete from fiesta_privado.premios_asignados where premio_id = old.id;
  end if;
  return null;
end;
$$;

create or replace function public.habilitar_entrega_directa(p_premio_id integer)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_asignacion fiesta_privado.premios_asignados%rowtype;
begin
  if auth.uid() is null or not public.es_admin() then
    raise exception 'No autorizado';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(205721106, 10);

  select a.* into v_asignacion
  from fiesta_privado.premios_asignados a
  join public.premios p on p.id = a.premio_id
  where a.premio_id = p_premio_id
  for key share of p;
  if not found then
    raise exception 'Este premio no tiene una asignación.';
  end if;

  if v_asignacion.resultado is not null
    or exists (select 1 from public.ganadores where premio_id = p_premio_id) then
    raise exception 'Este premio ya tiene un resultado.';
  end if;

  update fiesta_privado.premios_asignados
  set sin_inscripcion = true
  where premio_id = p_premio_id;
end;
$$;

create or replace function public.revelar_premio_asignado_sin_inscripcion(p_premio_id integer)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_asignacion fiesta_privado.premios_asignados%rowtype;
  v_colaborador public.nomina%rowtype;
  v_resultado jsonb;
begin
  if auth.uid() is null or not public.es_admin() then
    raise exception 'No autorizado';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(205721106, 10);

  select a.* into v_asignacion
  from fiesta_privado.premios_asignados a
  join public.premios p on p.id = a.premio_id
  where a.premio_id = p_premio_id
  for key share of p;
  if not found or not v_asignacion.sin_inscripcion then
    raise exception 'Este premio no tiene habilitada la entrega directa.';
  end if;

  if v_asignacion.resultado is not null then
    return v_asignacion.resultado;
  end if;

  if exists (select 1 from public.ganadores where premio_id = p_premio_id) then
    raise exception 'Este premio ya tiene un resultado.';
  end if;

  select n.* into v_colaborador
  from public.nomina n
  where n.identificacion = v_asignacion.identificacion
  for share;
  if not found then
    raise exception 'La persona asignada ya no aparece en la nómina.';
  end if;

  if exists (
    select 1 from public.ganadores g
    join public.registros r on r.numero = g.numero
    where r.identificacion = v_asignacion.identificacion
  ) then
    raise exception 'La persona ya recibió un premio.';
  end if;

  v_resultado := jsonb_build_object(
    'numero', null,
    'identificacion', v_colaborador.identificacion,
    'nombres', v_colaborador.nombres,
    'apellidos', v_colaborador.apellidos,
    'cargo', v_colaborador.cargo,
    'empresa', v_colaborador.empresa,
    'tipo_personal', v_colaborador.tipo_personal,
    'rango', null,
    'fecha', now(),
    'metodo', 'asignado'
  );

  update fiesta_privado.premios_asignados
  set resultado = v_resultado
  where premio_id = p_premio_id;

  return v_resultado;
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
      'listo', not a.sin_inscripcion and r.autoriza_datos is true and r.asistio is true
        and gp.premio_id is null and gr.numero is null,
      'sin_inscripcion', a.sin_inscripcion,
      'listo_sin_inscripcion', a.sin_inscripcion and a.resultado is null
        and n.identificacion is not null and gp.premio_id is null and gr.numero is null,
      'resultado', a.resultado
    ) order by a.premio_id), '[]'::json)
    from fiesta_privado.premios_asignados a
    join public.premios p on p.id = a.premio_id
    left join public.nomina n on n.identificacion = a.identificacion
    left join public.registros r on r.identificacion = a.identificacion
    left join public.ganadores gp on gp.premio_id = p.id
    left join public.ganadores gr on gr.numero = r.numero
  );
end;
$$;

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

  perform pg_catalog.pg_advisory_xact_lock(205721106, 10);

  perform 1 from public.premios where id = p_premio_id for key share;
  if not found then
    raise exception 'El premio no existe.';
  end if;

  if exists (select 1 from public.ganadores where premio_id = p_premio_id) then
    raise exception 'Este premio ya tiene ganador.';
  end if;

  if exists (
    select 1 from fiesta_privado.premios_asignados
    where premio_id = p_premio_id and resultado is not null
  ) then
    raise exception 'Este premio ya tiene un resultado.';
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

  insert into fiesta_privado.premios_asignados as actual (premio_id, identificacion)
  values (p_premio_id, v_identificacion)
  on conflict (premio_id) do update
    set identificacion = excluded.identificacion,
        sin_inscripcion = actual.sin_inscripcion and actual.identificacion = excluded.identificacion;
end;
$$;

-- La ruta con boleta, incluso si el cliente está desactualizado, no puede
-- guardar como ganador a quien recibirá una entrega directa.
create or replace function fiesta_privado.validar_ganador()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_identificacion text;
  v_sin_inscripcion boolean;
begin
  perform pg_catalog.pg_advisory_xact_lock(205721106, 10);

  select a.identificacion, a.sin_inscripcion into v_identificacion, v_sin_inscripcion
  from fiesta_privado.premios_asignados a
  where a.premio_id = new.premio_id;

  if v_sin_inscripcion is true then
    raise exception 'Este premio tiene habilitada la entrega directa.';
  end if;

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

revoke all on function fiesta_privado.limpiar_premios_asignados() from public, anon, authenticated;
revoke all on function fiesta_privado.validar_ganador() from public, anon, authenticated;
revoke all on function public.habilitar_entrega_directa(integer) from public, anon, authenticated;
revoke all on function public.revelar_premio_asignado_sin_inscripcion(integer) from public, anon, authenticated;
grant execute on function public.habilitar_entrega_directa(integer) to authenticated;
grant execute on function public.revelar_premio_asignado_sin_inscripcion(integer) to authenticated;
-- Las funciones reemplazadas conservan los permisos de la migración 10.

notify pgrst, 'reload schema';
