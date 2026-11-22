-- =====================================================================
--  Alumni GSJC Rabat : base de données (Supabase / PostgreSQL)
--  Étape 1 : inscription, profil + photo, validation par le CPE.
--
--  À COLLER EN ENTIER dans Supabase > SQL Editor > New query > Run.
--  Le script peut être relancé sans danger (il ne supprime aucune donnée).
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Table des profils
-- ---------------------------------------------------------------------
create table if not exists public.profiles (
  id               uuid primary key references auth.users(id) on delete cascade,
  email            text not null,
  role             text not null default 'member' check (role in ('member','admin')),
  status           text not null default 'draft'  check (status in ('draft','pending','approved','rejected')),
  member_type      text not null default 'alumni' check (member_type in ('alumni','student','staff')),

  first_name       text check (char_length(first_name) between 1 and 80),
  last_name        text check (char_length(last_name)  between 1 and 80),

  -- Anciens élèves
  graduation_year  int  check (graduation_year between 1990 and 2100),
  country          text check (char_length(country) <= 80),
  city             text check (char_length(city) <= 80),
  school           text check (char_length(school) <= 150),
  program          text check (char_length(program) <= 150),

  -- Lycéens
  class_level      text check (class_level in ('Seconde','Première','Terminale')),
  target_program   text check (char_length(target_program) <= 150),

  -- Personnel
  job_title        text check (char_length(job_title) <= 120),

  -- Réseaux sociaux (Instagram : identifiant seul ; LinkedIn : lien https)
  instagram        text check (instagram ~ '^[A-Za-z0-9._]{1,30}$'),
  linkedin         text check (char_length(linkedin) <= 200
                               and linkedin ~* '^https://([a-z0-9-]+\.)?linkedin\.com/[^[:space:]]+$'),

  photo_path       text check (char_length(photo_path) <= 200),

  -- Modes de contact acceptés
  contact_email    boolean not null default false,
  contact_message  boolean not null default false,
  contact_chat     boolean not null default false,

  -- Ce que les autres membres peuvent voir
  show_photo       boolean not null default true,
  show_email       boolean not null default false,
  show_social      boolean not null default true,
  show_location    boolean not null default true,
  show_study       boolean not null default true,

  consent_at       timestamptz,          -- date du consentement RGPD
  review_note      text check (char_length(review_note) <= 1000),
  reviewed_by      uuid references auth.users(id) on delete set null,
  reviewed_at      timestamptz,
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now()
);

create index if not exists profiles_status_idx on public.profiles (status, updated_at desc);

-- Position sur la carte (ville d'études) : calculée par l'application à partir
-- d'une liste de villes, jamais envoyée à un service extérieur.
alter table public.profiles add column if not exists country_code text
  check (country_code ~ '^[A-Z]{2}$');
alter table public.profiles add column if not exists lat double precision
  check (lat between -90 and 90);
alter table public.profiles add column if not exists lng double precision
  check (lng between -180 and 180);

-- Propriétaire de l'application (super-administrateur). Ne se change que depuis l'éditeur SQL
-- de Supabase : aucun compte, pas même le sien, ne peut s'attribuer ou retirer ce statut.
alter table public.profiles add column if not exists is_owner boolean not null default false;

-- Domaine d'études (liste fixe) : indispensable pour des statistiques par filière fiables.
alter table public.profiles add column if not exists study_field text
  check (study_field in ('law','health','engineering','it','business','humanities','arts','comms','education','other'));

-- Une photo doit toujours se trouver dans le dossier de son propriétaire.
do $$
begin
  alter table public.profiles
    add constraint profiles_photo_owner
    check (photo_path is null or photo_path like id::text || '/%');
exception when duplicate_object then null;
end $$;

-- ---------------------------------------------------------------------
-- 2. Messages entre l'administration et un candidat
-- ---------------------------------------------------------------------
create table if not exists public.admin_messages (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references public.profiles(id) on delete cascade,
  from_admin  boolean not null default false,
  sender_id   uuid default auth.uid() references auth.users(id) on delete set null,
  body        text not null check (char_length(body) between 1 and 2000),
  created_at  timestamptz not null default now()
);

create index if not exists admin_messages_user_idx on public.admin_messages (user_id, created_at);

-- ---------------------------------------------------------------------
-- 3. Fonctions utilitaires
-- ---------------------------------------------------------------------
-- Vrai si la personne connectée est un administrateur validé.
create or replace function public.is_admin()
returns boolean
language sql stable security definer
set search_path = public
as $$
  select exists (
    select 1 from public.profiles
    where id = auth.uid() and role = 'admin' and status = 'approved'
  );
$$;

-- Vrai si la personne connectée est le propriétaire de l'application.
create or replace function public.is_owner()
returns boolean
language sql stable security definer
set search_path = public
as $$
  select exists (
    select 1 from public.profiles
    where id = auth.uid() and role = 'admin' and status = 'approved' and is_owner
  );
$$;

-- Vérifie qu'un profil est complet (champs + photo + consentement obligatoires).
create or replace function public.assert_profile_complete(p public.profiles)
returns void
language plpgsql
as $$
begin
  if coalesce(p.first_name,'') = '' or coalesce(p.last_name,'') = ''
     or p.photo_path is null or p.photo_path not like p.id::text || '/%'
     or p.consent_at is null then
    raise exception 'Profil incomplet : nom, prénom, photo et consentement sont obligatoires';
  end if;

  if p.member_type = 'alumni' and (
       p.graduation_year is null
       or coalesce(p.country,'') = '' or coalesce(p.city,'') = ''
       or coalesce(p.school,'')  = '' or coalesce(p.program,'') = ''
       or (p.linkedin is null and p.instagram is null)) then
    raise exception 'Profil incomplet : renseignez toutes les informations d''études et un réseau social';
  end if;

  if p.member_type = 'student' and (
       p.class_level is null or coalesce(p.target_program,'') = '') then
    raise exception 'Profil incomplet : renseignez votre classe et votre projet d''orientation';
  end if;

  if p.member_type = 'staff' and coalesce(p.job_title,'') = '' then
    raise exception 'Profil incomplet : renseignez votre fonction';
  end if;
end;
$$;

-- Règle des adresses e-mail, appliquée par la base (impossible à contourner depuis l'écran) :
--   lycéens            : prenom.nom@gsjc.ma (le prénom peut se réduire à une ou deux lettres,
--                        ex. a.boulami@gsjc.ma ; tirets autorisés ; jusqu'à 3 chiffres en fin de nom)
--   personnel          : une adresse @gsjc.ma
--   anciens élèves     : une adresse personnelle (les adresses @gsjc.ma leur sont fermées)
-- Pour changer de domaine, remplacer « gsjc\.ma » ci-dessous (et SCHOOL_EMAIL_DOMAIN dans config.js).
create or replace function public.email_ok_for_type(em text, mt text)
returns boolean
language sql immutable
as $$
  select case
    when mt = 'student' then lower(trim(coalesce(em, ''))) ~ '^[a-z]+(-[a-z]+)*\.[a-z]+(-[a-z]+)*[0-9]{0,3}@gsjc\.ma$'
    when mt = 'staff'   then lower(trim(coalesce(em, ''))) ~ '^[^@[:space:]]+@gsjc\.ma$'
    else                     lower(trim(coalesce(em, ''))) !~ '@gsjc\.ma$'
  end;
$$;

-- Refuse la création d'un compte dont l'adresse ne respecte pas la règle de son type.
create or replace function public.enforce_signup_rules()
returns trigger
language plpgsql security definer
set search_path = public
as $$
declare
  mt text := coalesce(new.raw_user_meta_data->>'member_type', 'alumni');
begin
  if mt not in ('alumni','student','staff') then mt := 'alumni'; end if;
  if not public.email_ok_for_type(new.email, mt) then
    raise exception 'Adresse e-mail non conforme pour ce type de compte';
  end if;
  return new;
end;
$$;

drop trigger if exists enforce_signup_rules on auth.users;
create trigger enforce_signup_rules
  before insert on auth.users
  for each row execute function public.enforce_signup_rules();

-- Même règle si l'adresse est modifiée plus tard ; le profil reste synchronisé.
create or replace function public.enforce_email_change()
returns trigger
language plpgsql security definer
set search_path = public
as $$
declare
  mt text;
begin
  if new.email is not distinct from old.email then
    return new;
  end if;
  select member_type into mt from public.profiles where id = new.id;
  if mt is not null and not public.email_ok_for_type(new.email, mt) then
    raise exception 'Adresse e-mail non conforme pour ce type de compte';
  end if;
  update public.profiles set email = lower(trim(new.email)) where id = new.id;
  return new;
end;
$$;

drop trigger if exists enforce_email_change on auth.users;
create trigger enforce_email_change
  before update of email on auth.users
  for each row execute function public.enforce_email_change();

-- Crée automatiquement un profil vide à chaque nouveau compte.
create or replace function public.handle_new_user()
returns trigger
language plpgsql security definer
set search_path = public
as $$
declare
  mt text := coalesce(new.raw_user_meta_data->>'member_type', 'alumni');
begin
  if mt not in ('alumni','student','staff') then mt := 'alumni'; end if;
  insert into public.profiles (id, email, member_type) values (new.id, new.email, mt);
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- Empêche un membre de se valider lui-même ou de modifier ses droits.
create or replace function public.guard_profile()
returns trigger
language plpgsql security definer
set search_path = public
as $$
begin
  new.updated_at := now();

  -- Éditeur SQL / service interne : aucune restriction.
  if auth.uid() is null then
    return new;
  end if;

  -- Administrateur : valide et gère les membres ; la décision est horodatée.
  -- Seul le propriétaire gère les administrateurs (nommer, retirer, supprimer).
  if public.is_admin() then
    if new.is_owner is distinct from old.is_owner then
      raise exception 'Le statut de propriétaire ne se modifie que depuis Supabase';
    end if;

    if new.role = 'admin' and old.role is distinct from 'admin' and new.member_type <> 'staff' then
      raise exception 'Seul le personnel du lycée peut être administrateur';
    end if;

    if public.is_owner() then
      if old.id = auth.uid() and (new.role is distinct from old.role or new.status is distinct from old.status) then
        raise exception 'Le propriétaire ne peut pas modifier son propre rôle ni son statut';
      end if;
      if old.is_owner and old.id <> auth.uid() then
        raise exception 'Un propriétaire ne peut pas être modifié par un autre compte';
      end if;
      -- Trace des décisions du propriétaire concernant les administrateurs.
      if (old.role = 'admin' or new.role = 'admin')
         and (new.role is distinct from old.role or new.status is distinct from old.status) then
        insert into public.admin_log (actor, actor_email, action, target_id, target_email, detail)
        values (auth.uid(), (select p.email from public.profiles p where p.id = auth.uid()),
                case when new.role = 'admin' and old.role is distinct from 'admin' then 'promote_admin'
                     when old.role = 'admin' and new.role is distinct from 'admin' then 'demote_admin'
                     else 'admin_status_change' end,
                old.id, old.email,
                jsonb_build_object('from_role', old.role, 'to_role', new.role,
                                   'from_status', old.status, 'to_status', new.status));
      end if;
    else
      if old.id = auth.uid() then
        if new.role is distinct from old.role or new.status is distinct from old.status then
          raise exception 'Vous ne pouvez pas modifier votre propre rôle ni votre statut';
        end if;
      elsif old.role = 'admin' or old.is_owner then
        raise exception 'Seul le propriétaire peut modifier un administrateur';
      end if;
      if new.role is distinct from old.role then
        raise exception 'Seul le propriétaire peut nommer ou retirer un administrateur';
      end if;
    end if;

    if new.status is distinct from old.status and new.status in ('approved','rejected') then
      new.reviewed_by := auth.uid();
      new.reviewed_at := now();
    end if;
    return new;
  end if;

  -- Membre ordinaire.
  if new.id <> old.id or new.email <> old.email or new.role <> old.role
     or new.review_note is distinct from old.review_note
     or new.reviewed_by is distinct from old.reviewed_by
     or new.reviewed_at is distinct from old.reviewed_at then
    raise exception 'Modification non autorisée';
  end if;

  if new.status is distinct from old.status then
    if not (old.status in ('draft','rejected') and new.status = 'pending') then
      raise exception 'Changement de statut non autorisé';
    end if;
  end if;

  if old.status = 'approved' and new.member_type <> old.member_type then
    raise exception 'Le type de compte ne peut plus être modifié';
  end if;

  if new.member_type <> old.member_type and not public.email_ok_for_type(new.email, new.member_type) then
    raise exception 'Ce type de compte n''est pas compatible avec votre adresse e-mail';
  end if;

  if new.status in ('pending','approved') then
    perform public.assert_profile_complete(new);
  end if;

  return new;
end;
$$;

drop trigger if exists guard_profile on public.profiles;
create trigger guard_profile
  before update on public.profiles
  for each row execute function public.guard_profile();

-- Droit à l'effacement : la personne supprime elle-même son compte.
-- (La photo est supprimée par l'application avant cet appel.)
create or replace function public.delete_my_account()
returns void
language plpgsql security definer
set search_path = public, auth
as $$
begin
  if auth.uid() is null then
    raise exception 'Non connecté';
  end if;
  delete from auth.users where id = auth.uid();
end;
$$;

revoke all on function public.delete_my_account() from public, anon;
grant execute on function public.delete_my_account() to authenticated;

-- ---------------------------------------------------------------------
-- 4. Règles de sécurité (Row Level Security)
-- ---------------------------------------------------------------------
alter table public.profiles       enable row level security;
alter table public.admin_messages enable row level security;

-- Profils : chacun voit et modifie le sien ; l'administration voit tout.
-- (L'annuaire entre membres viendra à l'étape suivante, via une vue
--  qui respecte les choix de visibilité de chacun.)
drop policy if exists profiles_select on public.profiles;
create policy profiles_select on public.profiles
  for select to authenticated
  using (id = (select auth.uid()) or public.is_admin());

drop policy if exists profiles_update on public.profiles;
create policy profiles_update on public.profiles
  for update to authenticated
  using      (id = (select auth.uid()) or public.is_admin())
  with check (id = (select auth.uid()) or public.is_admin());

-- Messages : visibles par le candidat concerné et par l'administration.
drop policy if exists messages_select on public.admin_messages;
create policy messages_select on public.admin_messages
  for select to authenticated
  using (user_id = (select auth.uid()) or public.is_admin());

drop policy if exists messages_insert on public.admin_messages;
create policy messages_insert on public.admin_messages
  for insert to authenticated
  with check (
    sender_id = (select auth.uid())
    and (
      (from_admin = true  and public.is_admin())
      or (from_admin = false and user_id = (select auth.uid()))
    )
  );

-- ---------------------------------------------------------------------
-- 5. Stockage des photos (privé : visibles seulement via lien temporaire)
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('avatars', 'avatars', false, 2097152, array['image/jpeg','image/png','image/webp'])
on conflict (id) do update
  set file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists avatars_select on storage.objects;
create policy avatars_select on storage.objects
  for select to authenticated
  using (bucket_id = 'avatars'
         and ((storage.foldername(name))[1] = (select auth.uid())::text or public.is_admin()));

drop policy if exists avatars_insert on storage.objects;
create policy avatars_insert on storage.objects
  for insert to authenticated
  with check (bucket_id = 'avatars'
              and (storage.foldername(name))[1] = (select auth.uid())::text);

drop policy if exists avatars_update on storage.objects;
create policy avatars_update on storage.objects
  for update to authenticated
  using      (bucket_id = 'avatars' and (storage.foldername(name))[1] = (select auth.uid())::text)
  with check (bucket_id = 'avatars' and (storage.foldername(name))[1] = (select auth.uid())::text);

drop policy if exists avatars_delete on storage.objects;
create policy avatars_delete on storage.objects
  for delete to authenticated
  using (bucket_id = 'avatars' and (storage.foldername(name))[1] = (select auth.uid())::text);

-- ---------------------------------------------------------------------
-- 6. Annuaire des alumni (étape 2)
--    Le serveur applique les choix de visibilité de chacun : un champ
--    masqué n'est JAMAIS envoyé aux autres membres.
--    Seuls les alumni validés sont listés (les lycéens mineurs ne le sont pas).
-- ---------------------------------------------------------------------
-- Vrai si la personne connectée est un membre validé.
create or replace function public.is_member()
returns boolean
language sql stable security definer
set search_path = public
as $$
  select exists (
    select 1 from public.profiles
    where id = auth.uid() and status = 'approved'
  );
$$;

-- (le format de réponse change : on supprime l'ancienne version avant de recréer)
drop function if exists public.directory_list();

create or replace function public.directory_list()
returns table (
  id uuid, first_name text, last_name text, graduation_year int,
  country text, city text, school text, program text,
  linkedin text, instagram text, photo_path text,
  contact_email boolean, contact_message boolean, contact_chat boolean,
  email text, country_code text, lat double precision, lng double precision, study_field text
)
language sql stable security definer
set search_path = public
as $$
  select
    p.id, p.first_name, p.last_name, p.graduation_year,
    case when p.show_location then p.country end,
    case when p.show_location then p.city end,
    case when p.show_study    then p.school end,
    case when p.show_study    then p.program end,
    case when p.show_social   then p.linkedin end,
    case when p.show_social   then p.instagram end,
    case when p.show_photo    then p.photo_path end,
    p.contact_email, p.contact_message, p.contact_chat,
    case when p.contact_email then p.email end,  -- e-mail partagé seulement si la personne accepte ce contact
    case when p.show_location then p.country_code end,
    case when p.show_location then p.lat end,
    case when p.show_location then p.lng end,
    case when p.show_study then p.study_field end
  from public.profiles p
  where public.is_member()
    and p.status = 'approved'
    and p.member_type = 'alumni'
  order by lower(p.last_name), lower(p.first_name)
  limit 5000;
$$;

revoke all on function public.directory_list() from public, anon;
grant execute on function public.directory_list() to authenticated;

-- Une photo n'est lisible par les autres membres que si son propriétaire
-- est un alumni validé qui a choisi de l'afficher.
create or replace function public.can_view_photo(path text)
returns boolean
language sql stable security definer
set search_path = public
as $$
  select public.is_member() and exists (
    select 1 from public.profiles p
    where p.photo_path = path
      and p.status = 'approved'
      and p.member_type in ('alumni', 'staff')
      and p.show_photo
  );
$$;

drop policy if exists avatars_select_members on storage.objects;
create policy avatars_select_members on storage.objects
  for select to authenticated
  using (bucket_id = 'avatars' and public.can_view_photo(name));

-- ---------------------------------------------------------------------
-- 7. Messagerie entre membres (étape 3)
--    Conversations privées à deux. L'administration ne peut lire une
--    conversation que si l'un des participants la signale.
-- ---------------------------------------------------------------------
alter table public.profiles add column if not exists admin_thread_read_at timestamptz;

create table if not exists public.conversations (
  id               uuid primary key default gen_random_uuid(),
  user_a           uuid not null references public.profiles(id) on delete cascade,
  user_b           uuid not null references public.profiles(id) on delete cascade,
  started_by       uuid not null references public.profiles(id) on delete cascade,
  created_at       timestamptz not null default now(),
  check (user_a < user_b),
  unique (user_a, user_b)
);

create table if not exists public.messages (
  id               bigint generated always as identity primary key,
  conversation_id  uuid not null references public.conversations(id) on delete cascade,
  sender_id        uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  body             text not null check (char_length(body) between 1 and 2000),
  created_at       timestamptz not null default now()
);
create index if not exists messages_conv_idx on public.messages (conversation_id, created_at);

-- Message retiré par son auteur (son contenu est alors effacé).
alter table public.messages add column if not exists retracted_at timestamptz;
do $$
begin
  alter table public.messages drop constraint if exists messages_body_check;
  alter table public.messages add constraint messages_body_check
    check (char_length(body) <= 2000 and (retracted_at is not null or char_length(body) >= 1));
end $$;

create table if not exists public.conversation_reads (
  conversation_id  uuid not null references public.conversations(id) on delete cascade,
  user_id          uuid not null references public.profiles(id) on delete cascade,
  last_read_at     timestamptz not null default now(),
  primary key (conversation_id, user_id)
);

-- Date à laquelle chaque participant a supprimé la conversation « pour lui » : les messages
-- antérieurs ne lui sont plus montrés ; l'autre participant garde les siens.
alter table public.conversation_reads add column if not exists cleared_at timestamptz;

create table if not exists public.reports (
  id               bigint generated always as identity primary key,
  conversation_id  uuid not null references public.conversations(id) on delete cascade,
  reporter_id      uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  reason           text not null check (char_length(reason) between 3 and 1000),
  status           text not null default 'open' check (status in ('open','closed')),
  created_at       timestamptz not null default now(),
  handled_by       uuid references public.profiles(id) on delete set null,
  handled_at       timestamptz
);
create index if not exists reports_status_idx on public.reports (status, created_at);

-- Fonctions d'appui (évitent les boucles entre règles de sécurité)
create or replace function public.is_participant(cid uuid)
returns boolean
language sql stable security definer
set search_path = public
as $$
  select exists (
    select 1 from public.conversations c
    where c.id = cid and auth.uid() in (c.user_a, c.user_b)
  );
$$;

create or replace function public.is_reported(cid uuid)
returns boolean
language sql stable security definer
set search_path = public
as $$
  select exists (select 1 from public.reports r where r.conversation_id = cid);
$$;

-- Démarrer (ou retrouver) une conversation avec un membre.
create or replace function public.start_conversation(target uuid)
returns uuid
language plpgsql security definer
set search_path = public
as $$
declare
  me  uuid := auth.uid();
  a   uuid;
  b   uuid;
  cid uuid;
  t   public.profiles;
begin
  if me is null or not public.is_member() then
    raise exception 'Accès réservé aux membres validés';
  end if;
  if target = me then
    raise exception 'Vous ne pouvez pas vous écrire à vous-même';
  end if;

  select * into t from public.profiles where id = target and status = 'approved';
  if not found then
    raise exception 'Destinataire introuvable';
  end if;

  a := least(me, target);
  b := greatest(me, target);

  -- Une conversation existante reste utilisable, même si les préférences ont changé.
  select id into cid from public.conversations where user_a = a and user_b = b;
  if found then
    return cid;
  end if;

  if not (public.is_admin()
          or (t.member_type = 'alumni' and (t.contact_message or t.contact_chat))) then
    raise exception 'Cette personne n''accepte pas les messages dans l''application';
  end if;

  if (select count(*) from public.conversations
      where started_by = me and created_at > now() - interval '1 day') >= 20 then
    raise exception 'Limite atteinte : 20 nouvelles conversations par jour';
  end if;

  insert into public.conversations (user_a, user_b, started_by)
  values (a, b, me) returning id into cid;
  return cid;
end;
$$;

-- Liste de mes conversations avec le dernier message et le nombre de non lus.
-- (le format de réponse change : on supprime l'ancienne version avant de recréer)
drop function if exists public.my_conversations();

create or replace function public.my_conversations()
returns table (
  id uuid, other_id uuid, other_first text, other_last text, other_type text,
  other_photo text, last_body text, last_at timestamptz, last_sender uuid, unread bigint,
  last_retracted boolean, hidden boolean
)
language sql stable security definer
set search_path = public
as $$
  select
    c.id, o.id, o.first_name, o.last_name, o.member_type,
    case when o.show_photo then o.photo_path end,
    case when lm.retracted_at is null then lm.body end,
    coalesce(lm.created_at, c.created_at), lm.sender_id,
    (select count(*) from public.messages m
      where m.conversation_id = c.id
        and m.sender_id <> auth.uid()
        and m.retracted_at is null
        and m.created_at > coalesce(r.last_read_at, '-infinity'::timestamptz)
        and m.created_at > coalesce(r.cleared_at, '-infinity'::timestamptz)),
    (lm.retracted_at is not null),
    (r.cleared_at is not null and lm.id is null)
  from public.conversations c
  join public.profiles o
    on o.id = case when c.user_a = auth.uid() then c.user_b else c.user_a end
  left join public.conversation_reads r
    on r.conversation_id = c.id and r.user_id = auth.uid()
  left join lateral (
    select m.id, m.body, m.created_at, m.sender_id, m.retracted_at from public.messages m
    where m.conversation_id = c.id
      and m.created_at > coalesce(r.cleared_at, '-infinity'::timestamptz)
    order by m.created_at desc limit 1
  ) lm on true
  where public.is_member() and auth.uid() in (c.user_a, c.user_b)
  order by coalesce(lm.created_at, c.created_at) desc;
$$;

-- Nombre total de messages non lus (conversations + messages de l'administration).
create or replace function public.my_unread()
returns bigint
language sql stable security definer
set search_path = public
as $$
  select
    (select coalesce(sum(unread), 0) from public.my_conversations())::bigint
    + (select count(*) from public.admin_messages am
        where am.user_id = auth.uid() and am.from_admin
          and am.created_at > coalesce(
                (select p.admin_thread_read_at from public.profiles p where p.id = auth.uid()),
                '-infinity'::timestamptz));
$$;

-- Marquer une conversation comme lue.
create or replace function public.mark_conversation_read(cid uuid)
returns void
language plpgsql security definer
set search_path = public
as $$
begin
  if not public.is_participant(cid) then
    raise exception 'Conversation introuvable';
  end if;
  insert into public.conversation_reads (conversation_id, user_id, last_read_at)
  values (cid, auth.uid(), now())
  on conflict (conversation_id, user_id) do update set last_read_at = excluded.last_read_at;
end;
$$;

-- Confirmations de lecture (✓✓). Réciproque : si l'un des deux les désactive, aucun des deux ne les voit.
alter table public.profiles add column if not exists read_receipts boolean not null default true;

-- Quand l'autre participant a-t-il lu la conversation pour la dernière fois ?
create or replace function public.other_read_at(cid uuid)
returns table (enabled boolean, read_at timestamptz)
language plpgsql stable security definer
set search_path = public
as $$
declare
  other uuid;
  mine boolean;
  theirs boolean;
begin
  if not public.is_participant(cid) then
    raise exception 'Conversation introuvable';
  end if;
  select case when c.user_a = auth.uid() then c.user_b else c.user_a end into other
  from public.conversations c where c.id = cid;
  select p.read_receipts into mine from public.profiles p where p.id = auth.uid();
  select p.read_receipts into theirs from public.profiles p where p.id = other;
  if not coalesce(mine, true) or not coalesce(theirs, true) then
    return query select false, null::timestamptz;
    return;
  end if;
  return query select true, (select r.last_read_at from public.conversation_reads r
                             where r.conversation_id = cid and r.user_id = other);
end;
$$;

revoke all on function public.other_read_at(uuid) from public, anon;
grant execute on function public.other_read_at(uuid) to authenticated;

-- Supprimer une conversation « pour moi ». L'autre personne garde la sienne ; une conversation
-- signalée n'est jamais effacée ; elle l'est définitivement quand les deux l'ont supprimée.
create or replace function public.clear_conversation(cid uuid)
returns text
language plpgsql security definer
set search_path = public
as $$
declare
  c     public.conversations;
  other uuid;
  other_cleared timestamptz;
begin
  if not public.is_participant(cid) then
    raise exception 'Conversation introuvable';
  end if;

  insert into public.conversation_reads (conversation_id, user_id, last_read_at, cleared_at)
  values (cid, auth.uid(), now(), now())
  on conflict (conversation_id, user_id)
  do update set cleared_at = now(), last_read_at = now();

  select * into c from public.conversations where id = cid;
  other := case when c.user_a = auth.uid() then c.user_b else c.user_a end;
  select r.cleared_at into other_cleared from public.conversation_reads r
   where r.conversation_id = cid and r.user_id = other;

  if other_cleared is not null
     and not exists (select 1 from public.messages m
                     where m.conversation_id = cid and m.created_at > other_cleared)
     and not public.is_reported(cid) then
    delete from public.conversations where id = cid;
    return 'purged';
  end if;
  return 'cleared';
end;
$$;

-- Retirer un de mes messages : possible 5 minutes, jamais dans une conversation signalée.
-- Le contenu est effacé ; l'autre personne voit « Message retiré ».
create or replace function public.retract_message(mid bigint)
returns void
language plpgsql security definer
set search_path = public
as $$
declare
  m public.messages;
begin
  select * into m from public.messages where id = mid;
  if not found or m.sender_id <> auth.uid() or not public.is_participant(m.conversation_id) then
    raise exception 'Message introuvable';
  end if;
  if m.retracted_at is not null then
    return;
  end if;
  if public.is_reported(m.conversation_id) then
    raise exception 'Ce message ne peut plus être retiré : la conversation a été signalée';
  end if;
  if m.created_at < now() - interval '5 minutes' then
    raise exception 'Ce message ne peut plus être retiré (délai de 5 minutes dépassé)';
  end if;
  update public.messages set body = '', retracted_at = now() where id = mid;
end;
$$;

revoke all on function public.clear_conversation(uuid), public.retract_message(bigint)
  from public, anon;
grant execute on function public.clear_conversation(uuid), public.retract_message(bigint)
  to authenticated;

-- Anti-spam : 60 messages par heure et par personne.
create or replace function public.limit_message_rate()
returns trigger
language plpgsql security definer
set search_path = public
as $$
begin
  if (select count(*) from public.messages
      where sender_id = new.sender_id and created_at > now() - interval '1 hour') >= 60 then
    raise exception 'Trop de messages envoyés. Réessayez dans quelques minutes.';
  end if;
  return new;
end;
$$;

drop trigger if exists limit_message_rate on public.messages;
create trigger limit_message_rate
  before insert on public.messages
  for each row execute function public.limit_message_rate();

revoke all on function public.start_conversation(uuid), public.my_conversations(),
  public.my_unread(), public.mark_conversation_read(uuid) from public, anon;
grant execute on function public.start_conversation(uuid), public.my_conversations(),
  public.my_unread(), public.mark_conversation_read(uuid) to authenticated;

-- Règles de sécurité
alter table public.conversations      enable row level security;
alter table public.messages           enable row level security;
alter table public.conversation_reads enable row level security;
alter table public.reports            enable row level security;

drop policy if exists conversations_select on public.conversations;
create policy conversations_select on public.conversations
  for select to authenticated
  using (auth.uid() in (user_a, user_b) or (public.is_admin() and public.is_reported(id)));

-- Date de ma dernière suppression de cette conversation (null si jamais supprimée).
create or replace function public.my_cleared_at(cid uuid)
returns timestamptz
language sql stable security definer
set search_path = public
as $$
  select r.cleared_at from public.conversation_reads r
  where r.conversation_id = cid and r.user_id = auth.uid();
$$;

revoke all on function public.my_cleared_at(uuid) from public, anon;
grant execute on function public.my_cleared_at(uuid) to authenticated;

drop policy if exists chat_messages_select on public.messages;
create policy chat_messages_select on public.messages
  for select to authenticated
  using ((public.is_participant(conversation_id)
          and created_at > coalesce(public.my_cleared_at(conversation_id), '-infinity'::timestamptz))
         or (public.is_admin() and public.is_reported(conversation_id)));

drop policy if exists chat_messages_insert on public.messages;
create policy chat_messages_insert on public.messages
  for insert to authenticated
  with check (sender_id = (select auth.uid())
              and public.is_member()
              and public.is_participant(conversation_id));

drop policy if exists reports_select on public.reports;
create policy reports_select on public.reports
  for select to authenticated
  using (reporter_id = (select auth.uid()) or public.is_admin());

drop policy if exists reports_insert on public.reports;
create policy reports_insert on public.reports
  for insert to authenticated
  with check (reporter_id = (select auth.uid())
              and public.is_member()
              and public.is_participant(conversation_id));

drop policy if exists reports_update on public.reports;
create policy reports_update on public.reports
  for update to authenticated
  using (public.is_admin()) with check (public.is_admin());

-- Mises à jour en direct (messages, demandes d'inscription, messages de l'administration, signalements).
-- Les règles de sécurité ci-dessus s'appliquent aussi aux mises à jour en direct.
do $$
declare t text;
begin
  foreach t in array array['messages', 'admin_messages', 'profiles', 'reports'] loop
    begin
      execute format('alter publication supabase_realtime add table public.%I', t);
    exception
      when duplicate_object then null;   -- déjà ajoutée
      when undefined_object then null;   -- publication absente (hors Supabase)
    end;
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- 8. Actualités et agenda des événements (étape 5)
--    Publiés par l'administration ; visibles selon le public visé.
-- ---------------------------------------------------------------------
alter table public.profiles add column if not exists content_seen_at timestamptz;

create table if not exists public.news (
  id          uuid primary key default gen_random_uuid(),
  title       text not null check (char_length(title) between 3 and 140),
  body        text not null check (char_length(body) between 1 and 5000),
  image_path  text check (char_length(image_path) <= 200),
  audience    text not null default 'all' check (audience in ('all','alumni','student')),
  pinned      boolean not null default false,
  created_by  uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create index if not exists news_created_idx on public.news (created_at desc);

create table if not exists public.events (
  id           uuid primary key default gen_random_uuid(),
  title        text not null check (char_length(title) between 3 and 140),
  description  text check (char_length(description) <= 5000),
  location     text check (char_length(location) <= 200),
  starts_at    timestamptz not null,
  ends_at      timestamptz,
  capacity     int check (capacity between 1 and 10000),
  registration boolean not null default true,
  audience     text not null default 'all' check (audience in ('all','alumni','student')),
  image_path   text check (char_length(image_path) <= 200),
  created_by   uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  check (ends_at is null or ends_at >= starts_at)
);
create index if not exists events_start_idx on public.events (starts_at);

create table if not exists public.event_registrations (
  event_id    uuid not null references public.events(id) on delete cascade,
  user_id     uuid not null references public.profiles(id) on delete cascade,
  created_at  timestamptz not null default now(),
  primary key (event_id, user_id)
);

-- Le membre connecté fait-il partie du public visé ? (le personnel voit tout)
create or replace function public.audience_ok(a text)
returns boolean
language sql stable security definer
set search_path = public
as $$
  select public.is_member() and (
    a = 'all'
    or public.is_admin()
    or exists (
      select 1 from public.profiles p
      where p.id = auth.uid()
        and (p.member_type = 'staff'
             or (a = 'alumni'  and p.member_type = 'alumni')
             or (a = 'student' and p.member_type = 'student'))
    )
  );
$$;

-- Événements visibles, avec le nombre d'inscrits et mon inscription.
create or replace function public.events_list()
returns table (
  id uuid, title text, description text, location text,
  starts_at timestamptz, ends_at timestamptz, capacity int, registration boolean,
  audience text, image_path text, created_at timestamptz,
  registered bigint, mine boolean
)
language sql stable security definer
set search_path = public
as $$
  select
    e.id, e.title, e.description, e.location, e.starts_at, e.ends_at, e.capacity,
    e.registration, e.audience, e.image_path, e.created_at,
    (select count(*) from public.event_registrations r where r.event_id = e.id),
    exists (select 1 from public.event_registrations r
            where r.event_id = e.id and r.user_id = auth.uid())
  from public.events e
  where public.audience_ok(e.audience)
  order by e.starts_at;
$$;

-- S'inscrire (verrouille l'événement pour ne jamais dépasser le nombre de places).
create or replace function public.register_event(eid uuid)
returns bigint
language plpgsql security definer
set search_path = public
as $$
declare
  e public.events;
  n bigint;
begin
  if not public.is_member() then
    raise exception 'Accès réservé aux membres validés';
  end if;
  select * into e from public.events where id = eid for update;
  if not found or not public.audience_ok(e.audience) then
    raise exception 'Événement introuvable';
  end if;
  if not e.registration then
    raise exception 'Cet événement ne nécessite pas d''inscription';
  end if;
  if coalesce(e.ends_at, e.starts_at + interval '3 hours') < now() then
    raise exception 'Cet événement est terminé';
  end if;
  select count(*) into n from public.event_registrations where event_id = eid;
  if exists (select 1 from public.event_registrations where event_id = eid and user_id = auth.uid()) then
    return n;
  end if;
  if e.capacity is not null and n >= e.capacity then
    raise exception 'Cet événement est complet';
  end if;
  insert into public.event_registrations (event_id, user_id) values (eid, auth.uid());
  return n + 1;
end;
$$;

create or replace function public.unregister_event(eid uuid)
returns void
language plpgsql security definer
set search_path = public
as $$
begin
  delete from public.event_registrations where event_id = eid and user_id = auth.uid();
end;
$$;

-- Nouveautés non vues (publiées depuis la dernière visite, ou depuis la validation du compte).
create or replace function public.content_unseen()
returns bigint
language sql stable security definer
set search_path = public
as $$
  with me as (
    select coalesce(content_seen_at, reviewed_at, created_at) as since
    from public.profiles where id = auth.uid()
  )
  select
    (select count(*) from public.news n, me
      where public.audience_ok(n.audience) and n.created_at > me.since
        and n.created_by is distinct from auth.uid())
    + (select count(*) from public.events e, me
      where public.audience_ok(e.audience) and e.created_at > me.since
        and e.created_by is distinct from auth.uid());
$$;

create or replace function public.mark_content_seen()
returns void
language sql security definer
set search_path = public
as $$
  update public.profiles set content_seen_at = now() where id = auth.uid();
$$;

revoke all on function public.events_list(), public.register_event(uuid),
  public.unregister_event(uuid), public.content_unseen(), public.mark_content_seen()
  from public, anon;
grant execute on function public.events_list(), public.register_event(uuid),
  public.unregister_event(uuid), public.content_unseen(), public.mark_content_seen()
  to authenticated;

-- Règles de sécurité
alter table public.news                enable row level security;
alter table public.events              enable row level security;
alter table public.event_registrations enable row level security;

drop policy if exists news_select on public.news;
create policy news_select on public.news
  for select to authenticated using (public.audience_ok(audience));
drop policy if exists news_insert on public.news;
create policy news_insert on public.news
  for insert to authenticated with check (public.is_admin());
drop policy if exists news_update on public.news;
create policy news_update on public.news
  for update to authenticated using (public.is_admin()) with check (public.is_admin());
drop policy if exists news_delete on public.news;
create policy news_delete on public.news
  for delete to authenticated using (public.is_admin());

drop policy if exists events_select on public.events;
create policy events_select on public.events
  for select to authenticated using (public.audience_ok(audience));
drop policy if exists events_insert on public.events;
create policy events_insert on public.events
  for insert to authenticated with check (public.is_admin());
drop policy if exists events_update on public.events;
create policy events_update on public.events
  for update to authenticated using (public.is_admin()) with check (public.is_admin());
drop policy if exists events_delete on public.events;
create policy events_delete on public.events
  for delete to authenticated using (public.is_admin());

-- Inscriptions : chacun voit les siennes, l'administration voit tout.
-- (S'inscrire et se désinscrire passe par les fonctions ci-dessus.)
drop policy if exists registrations_select on public.event_registrations;
create policy registrations_select on public.event_registrations
  for select to authenticated using (user_id = (select auth.uid()) or public.is_admin());

-- Images de couverture : visibles par les membres, ajoutées par l'administration.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('content', 'content', false, 3145728, array['image/jpeg','image/png','image/webp'])
on conflict (id) do update
  set file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists content_select on storage.objects;
create policy content_select on storage.objects
  for select to authenticated using (bucket_id = 'content' and public.is_member());
drop policy if exists content_insert on storage.objects;
create policy content_insert on storage.objects
  for insert to authenticated with check (bucket_id = 'content' and public.is_admin());
drop policy if exists content_update on storage.objects;
create policy content_update on storage.objects
  for update to authenticated
  using (bucket_id = 'content' and public.is_admin())
  with check (bucket_id = 'content' and public.is_admin());
drop policy if exists content_delete on storage.objects;
create policy content_delete on storage.objects
  for delete to authenticated using (bucket_id = 'content' and public.is_admin());

-- Mises à jour en direct des nouvelles publications.
do $$
declare t text;
begin
  foreach t in array array['news', 'events'] loop
    begin
      execute format('alter publication supabase_realtime add table public.%I', t);
    exception
      when duplicate_object then null;
      when undefined_object then null;
    end;
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- 9. Offres de stage, d'alternance et d'emploi (étape 6)
--    Proposées par les alumni et le personnel, validées par l'administration.
-- ---------------------------------------------------------------------
create table if not exists public.offers (
  id            uuid primary key default gen_random_uuid(),
  author_id     uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  organization  text not null check (char_length(organization) between 2 and 120),
  title         text not null check (char_length(title) between 3 and 140),
  type          text not null check (type in ('internship','apprenticeship','job','other')),
  location      text check (char_length(location) <= 120),
  remote        boolean not null default false,
  description   text not null check (char_length(description) between 10 and 5000),
  apply_url     text check (char_length(apply_url) <= 300 and apply_url ~* '^https://[^[:space:]]+$'),
  apply_email   text check (char_length(apply_email) <= 150 and apply_email ~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'),
  deadline      date,
  duration      text check (char_length(duration) <= 80),
  audience      text not null default 'all' check (audience in ('all','alumni','student')),
  status        text not null default 'pending' check (status in ('pending','published','rejected','closed')),
  review_note   text check (char_length(review_note) <= 1000),
  reviewed_by   uuid references public.profiles(id) on delete set null,
  reviewed_at   timestamptz,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  check (apply_url is not null or apply_email is not null)
);
create index if not exists offers_status_idx on public.offers (status, created_at desc);

create or replace function public.can_post_offer()
returns boolean
language sql stable security definer
set search_path = public
as $$
  select exists (
    select 1 from public.profiles p
    where p.id = auth.uid() and p.status = 'approved'
      and (p.role = 'admin' or p.member_type in ('alumni', 'staff'))
  );
$$;

-- Garde-fous : un auteur ne peut ni se valider lui-même, ni modifier une offre
-- validée sans qu'elle repasse en validation.
create or replace function public.guard_offer()
returns trigger
language plpgsql security definer
set search_path = public
as $$
declare
  changed boolean;
begin
  new.updated_at := now();
  if auth.uid() is null then
    return new;
  end if;

  if public.is_admin() then
    if tg_op = 'INSERT' and new.status = 'pending' then
      new.status := 'published';                    -- les offres de l'administration sont publiées directement
    end if;
    if (tg_op = 'INSERT' or new.status is distinct from old.status) and new.status in ('published','rejected') then
      new.reviewed_by := auth.uid();
      new.reviewed_at := now();
    end if;
    return new;
  end if;

  if tg_op = 'INSERT' then
    new.status := 'pending';
    new.review_note := null; new.reviewed_by := null; new.reviewed_at := null;
    return new;
  end if;

  if new.author_id <> old.author_id or new.created_at <> old.created_at
     or new.review_note is distinct from old.review_note
     or new.reviewed_by is distinct from old.reviewed_by
     or new.reviewed_at is distinct from old.reviewed_at then
    raise exception 'Modification non autorisée';
  end if;

  changed := (new.title, new.organization, new.type, new.location, new.remote, new.description,
              new.apply_url, new.apply_email, new.deadline, new.duration, new.audience)
             is distinct from
             (old.title, old.organization, old.type, old.location, old.remote, old.description,
              old.apply_url, old.apply_email, old.deadline, old.duration, old.audience);

  if new.status is distinct from old.status then
    if new.status = 'closed' and not changed then
      null;                                         -- « offre pourvue »
    elsif new.status = 'pending' and old.status = 'rejected' then
      null;                                         -- renvoi après correction
    else
      raise exception 'Changement de statut non autorisé';
    end if;
  elsif changed then
    new.status := 'pending';                        -- toute modification repasse en validation
  end if;
  return new;
end;
$$;

drop trigger if exists guard_offer on public.offers;
create trigger guard_offer
  before insert or update on public.offers
  for each row execute function public.guard_offer();

-- Offres visibles, avec le nom de l'auteur (le profil de l'auteur n'est pas lisible directement).
create or replace function public.offers_list()
returns table (
  id uuid, organization text, title text, type text, location text, remote boolean,
  description text, apply_url text, apply_email text, deadline date, duration text,
  audience text, status text, review_note text, created_at timestamptz, reviewed_at timestamptz,
  author_name text, author_year int, author_admin boolean, mine boolean
)
language sql stable security definer
set search_path = public
as $$
  select
    o.id, o.organization, o.title, o.type, o.location, o.remote, o.description,
    o.apply_url, o.apply_email, o.deadline, o.duration, o.audience, o.status,
    case when o.author_id = auth.uid() or public.is_admin() then o.review_note end,
    o.created_at, o.reviewed_at,
    case when a.role = 'admin' then 'Administration GSJC'
         else trim(coalesce(a.first_name, '') || ' ' || coalesce(a.last_name, '')) end,
    a.graduation_year,
    (a.role = 'admin'),
    (o.author_id = auth.uid())
  from public.offers o
  left join public.profiles a on a.id = o.author_id
  where public.is_member()
    and (o.author_id = auth.uid() or public.is_admin()
         or (o.status = 'published' and public.audience_ok(o.audience)))
  order by o.created_at desc;
$$;

revoke all on function public.offers_list() from public, anon;
grant execute on function public.offers_list() to authenticated;

alter table public.offers enable row level security;

drop policy if exists offers_select on public.offers;
create policy offers_select on public.offers
  for select to authenticated
  using (author_id = (select auth.uid()) or public.is_admin()
         or (status = 'published' and public.audience_ok(audience)));

drop policy if exists offers_insert on public.offers;
create policy offers_insert on public.offers
  for insert to authenticated
  with check (author_id = (select auth.uid()) and public.can_post_offer());

drop policy if exists offers_update on public.offers;
create policy offers_update on public.offers
  for update to authenticated
  using (author_id = (select auth.uid()) or public.is_admin())
  with check (author_id = (select auth.uid()) or public.is_admin());

drop policy if exists offers_delete on public.offers;
create policy offers_delete on public.offers
  for delete to authenticated
  using (author_id = (select auth.uid()) or public.is_admin());

-- Les nouvelles offres comptent dans les « nouveautés » (même pastille que les actualités).
create or replace function public.content_unseen()
returns bigint
language sql stable security definer
set search_path = public
as $$
  with me as (
    select coalesce(content_seen_at, reviewed_at, created_at) as since
    from public.profiles where id = auth.uid()
  )
  select
    (select count(*) from public.news n, me
      where public.audience_ok(n.audience) and n.created_at > me.since
        and n.created_by is distinct from auth.uid())
    + (select count(*) from public.events e, me
      where public.audience_ok(e.audience) and e.created_at > me.since
        and e.created_by is distinct from auth.uid())
    + (select count(*) from public.offers o, me
      where o.status = 'published' and public.audience_ok(o.audience)
        and coalesce(o.reviewed_at, o.created_at) > me.since
        and o.author_id is distinct from auth.uid());
$$;

do $$
begin
  begin
    alter publication supabase_realtime add table public.offers;
  exception
    when duplicate_object then null;
    when undefined_object then null;
  end;
end $$;

-- Nouveautés par rubrique (actualités / agenda / offres) : une pastille par rubrique,
-- remise à zéro quand on ouvre la rubrique concernée.
alter table public.profiles add column if not exists news_seen_at   timestamptz;
alter table public.profiles add column if not exists events_seen_at timestamptz;
alter table public.profiles add column if not exists offers_seen_at timestamptz;

create or replace function public.content_unseen_by_kind()
returns table (news bigint, events bigint, offers bigint)
language sql stable security definer
set search_path = public
as $$
  with me as (
    select coalesce(content_seen_at, reviewed_at, created_at) as base,
           news_seen_at, events_seen_at, offers_seen_at
    from public.profiles where id = auth.uid()
  )
  select
    (select count(*) from public.news n, me
      where public.audience_ok(n.audience) and n.created_by is distinct from auth.uid()
        and n.created_at > greatest(me.base, coalesce(me.news_seen_at, me.base))),
    (select count(*) from public.events e, me
      where public.audience_ok(e.audience) and e.created_by is distinct from auth.uid()
        and e.created_at > greatest(me.base, coalesce(me.events_seen_at, me.base))),
    (select count(*) from public.offers o, me
      where o.status = 'published' and public.audience_ok(o.audience)
        and o.author_id is distinct from auth.uid()
        and coalesce(o.reviewed_at, o.created_at) > greatest(me.base, coalesce(me.offers_seen_at, me.base)));
$$;

-- Total des nouveautés (pastille de l'onglet « Actus »).
create or replace function public.content_unseen()
returns bigint
language sql stable security definer
set search_path = public
as $$
  select k.news + k.events + k.offers from public.content_unseen_by_kind() k;
$$;

-- Marquer une rubrique comme vue : 'news', 'events' ou 'offers'.
create or replace function public.mark_section_seen(kind text)
returns void
language plpgsql security definer
set search_path = public
as $$
begin
  if kind = 'news' then
    update public.profiles set news_seen_at = now() where id = auth.uid();
  elsif kind = 'events' then
    update public.profiles set events_seen_at = now() where id = auth.uid();
  elsif kind = 'offers' then
    update public.profiles set offers_seen_at = now() where id = auth.uid();
  end if;
end;
$$;

revoke all on function public.content_unseen_by_kind(), public.mark_section_seen(text) from public, anon;
grant execute on function public.content_unseen_by_kind(), public.mark_section_seen(text) to authenticated;

-- ---------------------------------------------------------------------
-- 10. Statistiques pour l'administration (étape 7)
--     Calculées par la base, réservées à l'administration.
-- ---------------------------------------------------------------------
-- Clé de regroupement : sans accents, sans majuscules, sans ponctuation.
create or replace function public.norm_key(t text)
returns text
language sql immutable
as $$
  select regexp_replace(
    translate(lower(trim(coalesce(t, ''))),
              'àâäáãåéèêëíìîïóòôöõúùûüýÿçñœ', 'aaaaaaeeeeiiiiooooouuuuyycno'),
    '[^a-z0-9]+', ' ', 'g');
$$;

create or replace function public.admin_stats(year_from int default null, year_to int default null)
returns jsonb
language plpgsql stable security definer
set search_path = public
as $$
declare
  res jsonb;
begin
  if not public.is_admin() then
    raise exception 'Accès réservé à l''administration';
  end if;

  with al as (
    select * from public.profiles
    where status = 'approved' and member_type = 'alumni'
      and (year_from is null or graduation_year >= year_from)
      and (year_to   is null or graduation_year <= year_to)
  )
  select jsonb_build_object(
    'members', (
      select jsonb_build_object(
        'alumni',   count(*) filter (where status = 'approved' and member_type = 'alumni'),
        'students', count(*) filter (where status = 'approved' and member_type = 'student'),
        'staff',    count(*) filter (where status = 'approved' and member_type = 'staff'),
        'pending',  count(*) filter (where status = 'pending'),
        'rejected', count(*) filter (where status = 'rejected'),
        'draft',    count(*) filter (where status = 'draft'))
      from public.profiles),
    'alumni_total', (select count(*) from al),
    'signups', (
      select coalesce(jsonb_agg(jsonb_build_object('k', to_char(m, 'YYYY-MM'), 'n', coalesce(c, 0)) order by m), '[]'::jsonb)
      from generate_series(date_trunc('month', now()) - interval '11 months', date_trunc('month', now()), interval '1 month') m
      left join (
        select date_trunc('month', created_at) as mm, count(*) as c
        from public.profiles where status <> 'draft' group by 1) s on s.mm = m),
    'by_country', (
      select coalesce(jsonb_agg(jsonb_build_object('k', k, 'n', n) order by n desc, k), '[]'::jsonb)
      from (select country as k, count(*) as n from al where country is not null group by country order by count(*) desc, country limit 15) t),
    'by_city', (
      select coalesce(jsonb_agg(jsonb_build_object('k', k, 'n', n) order by n desc, k), '[]'::jsonb)
      from (select city || ', ' || country as k, count(*) as n from al where city is not null and country is not null
            group by city, country order by count(*) desc, city limit 15) t),
    'by_school', (
      select coalesce(jsonb_agg(jsonb_build_object('k', k, 'n', n) order by n desc, k), '[]'::jsonb)
      from (select mode() within group (order by school) as k, count(*) as n from al where school is not null
            group by public.norm_key(school) order by count(*) desc, 1 limit 15) t),
    'by_program', (
      select coalesce(jsonb_agg(jsonb_build_object('k', k, 'n', n) order by n desc, k), '[]'::jsonb)
      from (select mode() within group (order by program) as k, count(*) as n from al where program is not null
            group by public.norm_key(program) order by count(*) desc, 1 limit 15) t),
    'by_field', (
      select coalesce(jsonb_agg(jsonb_build_object('k', k, 'n', n) order by n desc, k), '[]'::jsonb)
      from (select coalesce(study_field, 'unknown') as k, count(*) as n from al group by 1) t),
    'by_year', (
      select coalesce(jsonb_agg(jsonb_build_object('k', k, 'n', n) order by k), '[]'::jsonb)
      from (select graduation_year as k, count(*) as n from al where graduation_year is not null group by 1) t),
    'contact', (
      select jsonb_build_object(
        'email',   count(*) filter (where contact_email),
        'message', count(*) filter (where contact_message or contact_chat),
        'located', count(*) filter (where lat is not null),
        'total',   count(*)) from al),
    'activity', jsonb_build_object(
      'conversations',   (select count(*) from public.conversations),
      'messages_30d',    (select count(*) from public.messages where created_at > now() - interval '30 days'),
      'news',            (select count(*) from public.news),
      'events_upcoming', (select count(*) from public.events where coalesce(ends_at, starts_at + interval '3 hours') >= now()),
      'registrations',   (select count(*) from public.event_registrations),
      'offers_published',(select count(*) from public.offers where status = 'published'),
      'offers_pending',  (select count(*) from public.offers where status = 'pending'),
      'reports_open',    (select count(*) from public.reports where status = 'open'))
  ) into res;

  return res;
end;
$$;

revoke all on function public.admin_stats(int, int) from public, anon;
grant execute on function public.admin_stats(int, int) to authenticated;

-- ---------------------------------------------------------------------
-- 11. Propriétaire (super-administrateur)
--     Voir le mode d'emploi en bas de ce fichier pour créer le compte propriétaire.
-- ---------------------------------------------------------------------
-- Journal des décisions du propriétaire (visible de lui seul).
create table if not exists public.admin_log (
  id            bigint generated always as identity primary key,
  at            timestamptz not null default now(),
  actor         uuid references public.profiles(id) on delete set null,
  actor_email   text,
  action        text not null,
  target_id     uuid,
  target_email  text,
  detail        jsonb
);
create index if not exists admin_log_at_idx on public.admin_log (at desc);

alter table public.admin_log enable row level security;

drop policy if exists admin_log_select on public.admin_log;
create policy admin_log_select on public.admin_log
  for select to authenticated using (public.is_owner());

-- Supprimer définitivement un compte (profil, messages, inscriptions). Réservé au propriétaire.
-- Les photos sont supprimées par l'application juste avant cet appel.
create or replace function public.delete_member(target uuid)
returns void
language plpgsql security definer
set search_path = public, auth
as $$
declare
  t public.profiles;
begin
  if not public.is_owner() then
    raise exception 'Réservé au propriétaire de l''application';
  end if;
  select * into t from public.profiles where id = target;
  if not found then
    raise exception 'Compte introuvable';
  end if;
  if t.id = auth.uid() or t.is_owner then
    raise exception 'Ce compte ne peut pas être supprimé ici';
  end if;

  insert into public.admin_log (actor, actor_email, action, target_id, target_email, detail)
  values (auth.uid(), (select p.email from public.profiles p where p.id = auth.uid()),
          'delete_member', t.id, t.email,
          jsonb_build_object('role', t.role, 'type', t.member_type, 'status', t.status));

  delete from auth.users where id = target;
end;
$$;

revoke all on function public.delete_member(uuid) from public, anon;
grant execute on function public.delete_member(uuid) to authenticated;

-- Le propriétaire peut supprimer les photos d'un compte qu'il supprime.
drop policy if exists avatars_owner_delete on storage.objects;
create policy avatars_owner_delete on storage.objects
  for delete to authenticated
  using (bucket_id = 'avatars' and public.is_owner());

-- ---------------------------------------------------------------------
-- 12. Mentorat lycéen ↔ ancien élève
--     Un ancien élève se déclare « mentor ». Un lycéen lui adresse une demande ;
--     le CPE la relit et la valide AVANT qu'elle n'atteigne le mentor ; si le mentor
--     accepte, une conversation s'ouvre entre eux.
-- ---------------------------------------------------------------------
alter table public.profiles add column if not exists mentor_open boolean not null default false;
alter table public.profiles add column if not exists mentor_note text;

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'profiles_mentor_alumni') then
    alter table public.profiles add constraint profiles_mentor_alumni
      check (not mentor_open or member_type = 'alumni');
  end if;
  if not exists (select 1 from pg_constraint where conname = 'profiles_mentor_note_len') then
    alter table public.profiles add constraint profiles_mentor_note_len
      check (mentor_note is null or char_length(mentor_note) <= 300);
  end if;
end $$;

create table if not exists public.mentoring_requests (
  id              bigint generated always as identity primary key,
  student_id      uuid not null references public.profiles(id) on delete cascade,
  mentor_id       uuid not null references public.profiles(id) on delete cascade,
  message         text not null check (char_length(message) between 10 and 600),
  -- review : en attente du CPE · sent : transmise au mentor · accepted · declined (mentor) · rejected (CPE)
  status          text not null default 'review'
                  check (status in ('review','sent','accepted','declined','rejected')),
  review_note     text check (char_length(review_note) <= 500),
  reviewed_by     uuid references public.profiles(id) on delete set null,
  reviewed_at     timestamptz,
  answered_at     timestamptz,
  conversation_id uuid references public.conversations(id) on delete set null,
  created_at      timestamptz not null default now(),
  unique (student_id, mentor_id)
);
create index if not exists mentoring_status_idx on public.mentoring_requests (status);

-- Aucune écriture directe : tout passe par les fonctions ci-dessous.
alter table public.mentoring_requests enable row level security;
drop policy if exists mentoring_select on public.mentoring_requests;
create policy mentoring_select on public.mentoring_requests
  for select to authenticated
  using (public.is_admin());

-- Liste des mentors disponibles (mêmes règles de masquage que l'annuaire).
create or replace function public.mentors_list()
returns table (
  id uuid, first_name text, last_name text, graduation_year int,
  country text, city text, school text, program text, study_field text,
  photo_path text, mentor_note text
)
language sql stable security definer
set search_path = public
as $$
  select
    p.id, p.first_name, p.last_name, p.graduation_year,
    case when p.show_location then p.country end,
    case when p.show_location then p.city end,
    case when p.show_study    then p.school end,
    case when p.show_study    then p.program end,
    case when p.show_study    then p.study_field end,
    case when p.show_photo    then p.photo_path end,
    p.mentor_note
  from public.profiles p
  where public.is_member()
    and p.status = 'approved'
    and p.member_type = 'alumni'
    and p.mentor_open
    and p.id <> auth.uid()
  order by lower(p.last_name), lower(p.first_name)
  limit 1000;
$$;

-- Un lycéen envoie une demande (relue d'abord par le CPE).
create or replace function public.request_mentor(mentor uuid, msg text)
returns bigint
language plpgsql security definer
set search_path = public
as $$
declare
  me public.profiles;
  rid bigint;
begin
  select * into me from public.profiles where id = auth.uid();
  if not found or me.status <> 'approved' or me.member_type <> 'student' then
    raise exception 'Seuls les lycéens peuvent demander un mentorat';
  end if;
  if not exists (select 1 from public.profiles m
                 where m.id = mentor and m.status = 'approved' and m.member_type = 'alumni' and m.mentor_open) then
    raise exception 'Ce mentor n''est plus disponible';
  end if;
  if exists (select 1 from public.mentoring_requests where student_id = me.id and mentor_id = mentor) then
    raise exception 'Vous avez déjà envoyé une demande à ce mentor';
  end if;
  if (select count(*) from public.mentoring_requests
      where student_id = me.id and status in ('review','sent')) >= 3 then
    raise exception 'Limite atteinte : 3 demandes en cours maximum';
  end if;
  if char_length(btrim(coalesce(msg, ''))) < 10 then
    raise exception 'Votre message est trop court (10 caractères minimum)';
  end if;
  insert into public.mentoring_requests (student_id, mentor_id, message)
  values (me.id, mentor, left(btrim(msg), 600))
  returning id into rid;
  return rid;
end;
$$;

-- Le CPE (administrateur) valide ou refuse une demande.
create or replace function public.review_mentoring(rid bigint, approve boolean, note text default null)
returns void
language plpgsql security definer
set search_path = public
as $$
begin
  if not public.is_admin() then
    raise exception 'Accès réservé à l''administration';
  end if;
  update public.mentoring_requests
     set status = case when approve then 'sent' else 'rejected' end,
         review_note = left(nullif(btrim(coalesce(note, '')), ''), 500),
         reviewed_by = auth.uid(), reviewed_at = now()
   where id = rid and status = 'review';
  if not found then
    raise exception 'Demande introuvable ou déjà traitée';
  end if;
end;
$$;

-- Le mentor accepte (une conversation s'ouvre) ou décline.
create or replace function public.answer_mentoring(rid bigint, accept boolean)
returns uuid
language plpgsql security definer
set search_path = public
as $$
declare
  r   public.mentoring_requests;
  cid uuid;
begin
  select * into r from public.mentoring_requests
   where id = rid and mentor_id = auth.uid() and status = 'sent';
  if not found then
    raise exception 'Demande introuvable ou déjà traitée';
  end if;
  if accept then
    select id into cid from public.conversations
     where user_a = least(r.student_id, r.mentor_id) and user_b = greatest(r.student_id, r.mentor_id);
    if cid is null then
      insert into public.conversations (user_a, user_b, started_by)
      values (least(r.student_id, r.mentor_id), greatest(r.student_id, r.mentor_id), r.student_id)
      returning id into cid;
    end if;
    update public.mentoring_requests
       set status = 'accepted', answered_at = now(), conversation_id = cid where id = rid;
  else
    update public.mentoring_requests
       set status = 'declined', answered_at = now() where id = rid;
  end if;
  return cid;
end;
$$;

-- Le lycéen retire sa demande tant qu'elle n'a pas reçu de réponse.
create or replace function public.cancel_mentoring(rid bigint)
returns void
language plpgsql security definer
set search_path = public
as $$
begin
  delete from public.mentoring_requests
   where id = rid and student_id = auth.uid() and status in ('review','sent');
  if not found then
    raise exception 'Demande introuvable ou déjà traitée';
  end if;
end;
$$;

-- Mes demandes : côté lycéen (envoyées) ou côté mentor (reçues, seulement après validation du CPE).
create or replace function public.my_mentoring()
returns table (
  id bigint, role text, status text, message text, created_at timestamptz,
  other_id uuid, other_first text, other_last text, other_extra text,
  review_note text, conversation_id uuid
)
language sql stable security definer
set search_path = public
as $$
  select r.id, 'student'::text, r.status, r.message, r.created_at,
         m.id, m.first_name, m.last_name,
         nullif(concat_ws(' · ', case when m.graduation_year is not null then 'Promo ' || m.graduation_year end,
                          case when m.show_study then m.program end), ''),
         r.review_note, r.conversation_id
  from public.mentoring_requests r
  join public.profiles m on m.id = r.mentor_id
  where r.student_id = auth.uid()
  union all
  select r.id, 'mentor'::text, r.status, r.message, r.created_at,
         s.id, s.first_name, s.last_name,
         nullif(concat_ws(' · ', s.class_level, s.target_program), ''),
         null::text, r.conversation_id
  from public.mentoring_requests r
  join public.profiles s on s.id = r.student_id
  where r.mentor_id = auth.uid() and r.status in ('sent','accepted','declined')
  order by 5 desc;
$$;

-- Demandes à relire par le CPE.
create or replace function public.mentoring_pending()
returns table (
  id bigint, message text, created_at timestamptz,
  student_id uuid, student_first text, student_last text, student_class text, student_target text,
  mentor_id uuid, mentor_first text, mentor_last text, mentor_year int, mentor_program text
)
language sql stable security definer
set search_path = public
as $$
  select r.id, r.message, r.created_at,
         s.id, s.first_name, s.last_name, s.class_level, s.target_program,
         m.id, m.first_name, m.last_name, m.graduation_year, m.program
  from public.mentoring_requests r
  join public.profiles s on s.id = r.student_id
  join public.profiles m on m.id = r.mentor_id
  where public.is_admin() and r.status = 'review'
  order by r.created_at;
$$;

-- Pastille « à traiter » : demandes à relire (administrateur) ou demandes reçues (mentor).
create or replace function public.mentoring_todo()
returns bigint
language sql stable security definer
set search_path = public
as $$
  select case
    when public.is_admin() then (select count(*) from public.mentoring_requests where status = 'review')
    else (select count(*) from public.mentoring_requests where mentor_id = auth.uid() and status = 'sent')
  end;
$$;

revoke all on function public.mentors_list(), public.request_mentor(uuid, text),
  public.review_mentoring(bigint, boolean, text), public.answer_mentoring(bigint, boolean),
  public.cancel_mentoring(bigint), public.my_mentoring(), public.mentoring_pending(),
  public.mentoring_todo() from public, anon;
grant execute on function public.mentors_list(), public.request_mentor(uuid, text),
  public.review_mentoring(bigint, boolean, text), public.answer_mentoring(bigint, boolean),
  public.cancel_mentoring(bigint), public.my_mentoring(), public.mentoring_pending(),
  public.mentoring_todo() to authenticated;

-- ---------------------------------------------------------------------
-- 13. Import des anciens élèves (liste d'invitations)
--     Le CPE importe les adresses des anciens élèves connus. Elles servent à pré-remplir
--     leur inscription et à repérer ces personnes lors de la validation. Aucune inscription
--     n'est validée automatiquement : le CPE valide comme d'habitude.
-- ---------------------------------------------------------------------
create table if not exists public.invitations (
  id              bigint generated always as identity primary key,
  email           text not null
                  check (email = lower(email) and char_length(email) <= 254
                         and email ~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'
                         and email !~ '@gsjc\.ma$'),
  first_name      text check (char_length(first_name) <= 80),
  last_name       text check (char_length(last_name) <= 80),
  graduation_year int  check (graduation_year between 1990 and 2100),
  created_by      uuid references public.profiles(id) on delete set null,
  created_at      timestamptz not null default now()
);
create unique index if not exists invitations_email_uq on public.invitations (email);

alter table public.invitations enable row level security;
drop policy if exists invitations_admin on public.invitations;
create policy invitations_admin on public.invitations
  for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

-- Import en une fois : rows = [{email, first_name, last_name, graduation_year}, ...] (500 lignes max).
create or replace function public.import_invitations(rows jsonb)
returns jsonb
language plpgsql security definer
set search_path = public
as $$
declare
  r        jsonb;
  em       text;
  yr       int;
  added    int := 0;
  updated  int := 0;
  skipped  jsonb := '[]'::jsonb;
  existed  boolean;
begin
  if not public.is_admin() then
    raise exception 'Accès réservé à l''administration';
  end if;
  if jsonb_typeof(rows) <> 'array' then
    raise exception 'Format de liste invalide';
  end if;
  if jsonb_array_length(rows) > 500 then
    raise exception 'Limite : 500 lignes par import';
  end if;

  for r in select * from jsonb_array_elements(rows) loop
    em := lower(btrim(coalesce(r->>'email', '')));
    if em !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' or char_length(em) > 254 then
      skipped := skipped || jsonb_build_array(jsonb_build_object('email', em, 'reason', 'adresse invalide'));
      continue;
    end if;
    if em ~ '@gsjc\.ma$' then
      skipped := skipped || jsonb_build_array(jsonb_build_object('email', em, 'reason', 'adresse de l''école (les anciens utilisent une adresse personnelle)'));
      continue;
    end if;
    begin
      yr := nullif(btrim(coalesce(r->>'graduation_year', '')), '')::int;
    exception when others then
      yr := null;
    end;
    if yr is not null and (yr < 1990 or yr > 2100) then
      yr := null;
    end if;

    select exists (select 1 from public.invitations where email = em) into existed;
    insert into public.invitations (email, first_name, last_name, graduation_year, created_by)
    values (em, left(nullif(btrim(coalesce(r->>'first_name', '')), ''), 80),
                left(nullif(btrim(coalesce(r->>'last_name', '')), ''), 80), yr, auth.uid())
    on conflict (email) do update
      set first_name = coalesce(excluded.first_name, public.invitations.first_name),
          last_name  = coalesce(excluded.last_name,  public.invitations.last_name),
          graduation_year = coalesce(excluded.graduation_year, public.invitations.graduation_year);
    if existed then updated := updated + 1; else added := added + 1; end if;
  end loop;

  return jsonb_build_object('added', added, 'updated', updated, 'skipped', skipped);
end;
$$;

-- Liste des invitations avec l'état de chaque personne.
create or replace function public.invitations_status()
returns table (
  id bigint, email text, first_name text, last_name text, graduation_year int,
  created_at timestamptz, state text
)
language sql stable security definer
set search_path = public
as $$
  select i.id, i.email, i.first_name, i.last_name, i.graduation_year, i.created_at,
         case when p.id is null then 'invited'
              when p.status = 'draft' then 'started'
              else p.status end
  from public.invitations i
  left join public.profiles p on lower(p.email) = i.email
  where public.is_admin()
  order by i.created_at desc, i.id desc
  limit 3000;
$$;

-- Pré-remplissage de l'inscription pour la personne connectée.
create or replace function public.my_invitation()
returns table (first_name text, last_name text, graduation_year int)
language sql stable security definer
set search_path = public
as $$
  select i.first_name, i.last_name, i.graduation_year
  from public.invitations i
  join public.profiles p on lower(p.email) = i.email
  where p.id = auth.uid();
$$;

revoke all on function public.import_invitations(jsonb), public.invitations_status(),
  public.my_invitation() from public, anon;
grant execute on function public.import_invitations(jsonb), public.invitations_status(),
  public.my_invitation() to authenticated;

-- ---------------------------------------------------------------------
--  CRÉER LE COMPTE PROPRIÉTAIRE (une seule fois)
--   1. Créez un compte dans l'application avec VOTRE adresse personnelle (type « Ancien élève »).
--   2. Exécutez la requête ci-dessous dans l'éditeur SQL, en remplaçant l'adresse et vos noms :
--
--    update public.profiles
--    set member_type = 'staff', role = 'admin', status = 'approved', is_owner = true,
--        first_name = 'Votre prénom', last_name = 'Votre nom',
--        job_title = 'Propriétaire de l''application', consent_at = now()
--    where email = 'votre.adresse.perso@gmail.com'
--    returning email, role, status, is_owner;
-- ---------------------------------------------------------------------

-- =====================================================================
--  FIN. Pour vous nommer administrateur (APRÈS vous être inscrit sur
--  l'application), exécutez cette requête en remplaçant l'adresse :
--
--    update public.profiles
--    set role = 'admin', status = 'approved'
--    where email = 'votre.adresse@exemple.com';
-- =====================================================================
