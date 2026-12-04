-- Reparo do schema de produção (Recanto das Flores)
-- Reaplica TODAS as migrations de forma idempotente (pode rodar mais de uma vez)
-- e cria as tabelas que o app usa mas que nunca tiveram migration.
-- Colar no Supabase > SQL Editor e executar.
BEGIN;

-- Produção tem uma tabela profiles antiga (sem id, sem updated_at). Ajusta antes
-- de tudo, para que triggers e chaves estrangeiras abaixo funcionem.
DO $pre$
BEGIN
  IF to_regclass('public.profiles') IS NOT NULL THEN
    ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ NOT NULL DEFAULT now();
    -- sem chave primária o Postgres recusa UPDATE em tabela publicada no realtime
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'public.profiles'::regclass AND contype = 'p') THEN
      ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS id UUID NOT NULL DEFAULT gen_random_uuid();
      ALTER TABLE public.profiles ADD PRIMARY KEY (id);
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM pg_index i JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY(i.indkey)
      WHERE i.indrelid = 'public.profiles'::regclass AND i.indisunique AND i.indnatts = 1 AND a.attname = 'user_id'
    ) THEN
      CREATE UNIQUE INDEX profiles_user_id_key ON public.profiles(user_id);
    END IF;
  END IF;
END $pre$;

-- ============ 20260223034244_eca6e868-c85c-41ee-94c8-058fa2249693.sql ============

-- Create profiles table
CREATE TABLE IF NOT EXISTS public.profiles (
  id UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  user_id UUID NOT NULL UNIQUE REFERENCES auth.users(id) ON DELETE CASCADE,
  display_name TEXT,
  avatar_url TEXT,
  created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT now(),
  updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT now()
);

ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view their own profile" ON public.profiles;
CREATE POLICY "Users can view their own profile"
  ON public.profiles FOR SELECT USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can update their own profile" ON public.profiles;
CREATE POLICY "Users can update their own profile"
  ON public.profiles FOR UPDATE USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can insert their own profile" ON public.profiles;
CREATE POLICY "Users can insert their own profile"
  ON public.profiles FOR INSERT WITH CHECK (auth.uid() = user_id);

-- Create notifications table
CREATE TABLE IF NOT EXISTS public.notifications (
  id UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  title TEXT NOT NULL,
  message TEXT NOT NULL,
  read BOOLEAN NOT NULL DEFAULT false,
  created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT now()
);

ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view their own notifications" ON public.notifications;
CREATE POLICY "Users can view their own notifications"
  ON public.notifications FOR SELECT USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can update their own notifications" ON public.notifications;
CREATE POLICY "Users can update their own notifications"
  ON public.notifications FOR UPDATE USING (auth.uid() = user_id);

-- Trigger to auto-create profile on signup
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS TRIGGER AS $$
BEGIN
  INSERT INTO public.profiles (user_id, display_name)
  VALUES (NEW.id, COALESCE(NEW.raw_user_meta_data->>'display_name', split_part(NEW.email, '@', 1)));
  
  -- Create welcome notification
  INSERT INTO public.notifications (user_id, title, message)
  VALUES (NEW.id, '🌿 Bem-vindo ao Recanto das Flores!', 'Seja bem-vindo! Explore nossos produtos frescos direto da granja para sua mesa. Aproveite nossas ofertas e assinaturas!');
  
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();

-- Trigger for updated_at
CREATE OR REPLACE FUNCTION public.update_updated_at_column()
RETURNS TRIGGER AS $$
BEGIN
  NEW.updated_at = now();
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SET search_path = public;

DROP TRIGGER IF EXISTS update_profiles_updated_at ON public.profiles;
CREATE TRIGGER update_profiles_updated_at
  BEFORE UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();

-- Storage bucket for avatars
INSERT INTO storage.buckets (id, name, public) VALUES ('avatars', 'avatars', true) ON CONFLICT (id) DO NOTHING;

DROP POLICY IF EXISTS "Avatar images are publicly accessible" ON storage.objects;
CREATE POLICY "Avatar images are publicly accessible"
  ON storage.objects FOR SELECT USING (bucket_id = 'avatars');

DROP POLICY IF EXISTS "Users can upload their own avatar" ON storage.objects;
CREATE POLICY "Users can upload their own avatar"
  ON storage.objects FOR INSERT WITH CHECK (bucket_id = 'avatars' AND auth.uid()::text = (storage.foldername(name))[1]);

DROP POLICY IF EXISTS "Users can update their own avatar" ON storage.objects;
CREATE POLICY "Users can update their own avatar"
  ON storage.objects FOR UPDATE USING (bucket_id = 'avatars' AND auth.uid()::text = (storage.foldername(name))[1]);

DROP POLICY IF EXISTS "Users can delete their own avatar" ON storage.objects;
CREATE POLICY "Users can delete their own avatar"
  ON storage.objects FOR DELETE USING (bucket_id = 'avatars' AND auth.uid()::text = (storage.foldername(name))[1]);

-- ============ 20260224225123_e157a9e3-a5fe-4785-8a7f-ce82bb108f8b.sql ============

-- Table to store push notification subscriptions
CREATE TABLE IF NOT EXISTS public.push_subscriptions (
  id UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  user_id UUID NOT NULL,
  endpoint TEXT NOT NULL,
  p256dh TEXT NOT NULL,
  auth TEXT NOT NULL,
  created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT now(),
  UNIQUE(user_id, endpoint)
);

ALTER TABLE public.push_subscriptions ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view their own subscriptions" ON public.push_subscriptions;
CREATE POLICY "Users can view their own subscriptions"
ON public.push_subscriptions FOR SELECT
USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can insert their own subscriptions" ON public.push_subscriptions;
CREATE POLICY "Users can insert their own subscriptions"
ON public.push_subscriptions FOR INSERT
WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can delete their own subscriptions" ON public.push_subscriptions;
CREATE POLICY "Users can delete their own subscriptions"
ON public.push_subscriptions FOR DELETE
USING (auth.uid() = user_id);

-- Table to store VAPID keys (singleton)
CREATE TABLE IF NOT EXISTS public.vapid_keys (
  id INTEGER PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  public_key TEXT NOT NULL,
  private_key TEXT NOT NULL,
  created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT now()
);

ALTER TABLE public.vapid_keys ENABLE ROW LEVEL SECURITY;

-- Only service role can access VAPID keys (no public access)
-- Edge functions use service role key to read these

-- ============ 20260224225512_f5eef7d5-f1d7-42bd-a734-92cc8fd1dee9.sql ============

-- Update handle_new_user to also invoke send-push via pg_net (optional, won't break if not available)
-- For now, the push will be triggered from the application code when new notifications are created

-- Add an index for faster push subscription lookups
CREATE INDEX IF NOT EXISTS idx_push_subscriptions_user_id ON public.push_subscriptions(user_id);

-- ============ 20260225195004_5b702be3-a5cb-46df-b552-07f5f052be90.sql ============

-- Create role enum
DO $$ BEGIN CREATE TYPE public.app_role AS ENUM ('admin', 'moderator', 'user'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;

-- Create user_roles table
CREATE TABLE IF NOT EXISTS public.user_roles (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID REFERENCES auth.users(id) ON DELETE CASCADE NOT NULL,
  role app_role NOT NULL,
  UNIQUE (user_id, role)
);

ALTER TABLE public.user_roles ENABLE ROW LEVEL SECURITY;

-- Security definer function to check roles (avoids RLS recursion)
CREATE OR REPLACE FUNCTION public.has_role(_user_id UUID, _role app_role)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.user_roles
    WHERE user_id = _user_id AND role = _role
  )
$$;

-- RLS: admins can see all roles, users can see their own
DROP POLICY IF EXISTS "Users can view their own roles" ON public.user_roles;
CREATE POLICY "Users can view their own roles"
ON public.user_roles FOR SELECT
USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Admins can view all roles" ON public.user_roles;
CREATE POLICY "Admins can view all roles"
ON public.user_roles FOR SELECT
USING (public.has_role(auth.uid(), 'admin'));

-- Allow admins to insert notifications for any user
DROP POLICY IF EXISTS "Admins can insert notifications" ON public.notifications;
CREATE POLICY "Admins can insert notifications"
ON public.notifications FOR INSERT
WITH CHECK (public.has_role(auth.uid(), 'admin'));

-- ============ 20260226191236_8968e0ca-6b12-4d16-802c-5a0b00e575b6.sql ============

-- Create produtos table for barcode/QR scanning
CREATE TABLE IF NOT EXISTS public.produtos (
  id UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  nome TEXT NOT NULL,
  descricao TEXT,
  preco NUMERIC(10,2) NOT NULL,
  estoque INTEGER NOT NULL DEFAULT 0,
  categoria TEXT,
  validade DATE,
  lote TEXT,
  codigo_barras TEXT UNIQUE,
  qr_code_id TEXT UNIQUE,
  created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT now(),
  updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT now()
);

-- Enable RLS
ALTER TABLE public.produtos ENABLE ROW LEVEL SECURITY;

-- Products are publicly readable (anyone logged in can see them)
DROP POLICY IF EXISTS "Authenticated users can view products" ON public.produtos;
CREATE POLICY "Authenticated users can view products"
ON public.produtos FOR SELECT
USING (auth.uid() IS NOT NULL);

-- Only admins can manage products
DROP POLICY IF EXISTS "Admins can insert products" ON public.produtos;
CREATE POLICY "Admins can insert products"
ON public.produtos FOR INSERT
WITH CHECK (has_role(auth.uid(), 'admin'::app_role));

DROP POLICY IF EXISTS "Admins can update products" ON public.produtos;
CREATE POLICY "Admins can update products"
ON public.produtos FOR UPDATE
USING (has_role(auth.uid(), 'admin'::app_role));

DROP POLICY IF EXISTS "Admins can delete products" ON public.produtos;
CREATE POLICY "Admins can delete products"
ON public.produtos FOR DELETE
USING (has_role(auth.uid(), 'admin'::app_role));

-- Trigger for updated_at
DROP TRIGGER IF EXISTS update_produtos_updated_at ON public.produtos;
CREATE TRIGGER update_produtos_updated_at
BEFORE UPDATE ON public.produtos
FOR EACH ROW
EXECUTE FUNCTION public.update_updated_at_column();

-- ============ 20260301203716_fb771ddf-1889-4d1d-a1e2-d5d8a9bcf639.sql ============

-- Create purchase history table
CREATE TABLE IF NOT EXISTS public.purchase_history (
  id UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  user_id UUID NOT NULL,
  items JSONB NOT NULL,
  total NUMERIC NOT NULL,
  payment_method TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'completed',
  created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT now()
);

ALTER TABLE public.purchase_history ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view their own purchases" ON public.purchase_history;
CREATE POLICY "Users can view their own purchases"
ON public.purchase_history FOR SELECT
USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can insert their own purchases" ON public.purchase_history;
CREATE POLICY "Users can insert their own purchases"
ON public.purchase_history FOR INSERT
WITH CHECK (auth.uid() = user_id);

-- Create user_subscriptions table to track subscription type
CREATE TABLE IF NOT EXISTS public.user_subscriptions (
  id UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  user_id UUID NOT NULL UNIQUE,
  subscription_type TEXT NOT NULL, -- 'semanal' or 'quinzenal'
  quantity INTEGER NOT NULL,
  active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT now(),
  updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT now()
);

ALTER TABLE public.user_subscriptions ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view their own subscription" ON public.user_subscriptions;
CREATE POLICY "Users can view their own subscription"
ON public.user_subscriptions FOR SELECT
USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can insert their own subscription" ON public.user_subscriptions;
CREATE POLICY "Users can insert their own subscription"
ON public.user_subscriptions FOR INSERT
WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can update their own subscription" ON public.user_subscriptions;
CREATE POLICY "Users can update their own subscription"
ON public.user_subscriptions FOR UPDATE
USING (auth.uid() = user_id);

-- ============ 20260303030133_c5c93b7e-3b72-4830-947f-eab1ff86855b.sql ============

-- Table to track total cashback earned per user (cumulative, never decreases)
CREATE TABLE IF NOT EXISTS public.cashback_points (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL UNIQUE,
  total_earned numeric NOT NULL DEFAULT 0,
  display_name text,
  updated_at timestamp with time zone NOT NULL DEFAULT now()
);

ALTER TABLE public.cashback_points ENABLE ROW LEVEL SECURITY;

-- All authenticated users can see the ranking
DROP POLICY IF EXISTS "Authenticated users can view ranking" ON public.cashback_points;
CREATE POLICY "Authenticated users can view ranking"
ON public.cashback_points FOR SELECT
TO authenticated
USING (true);

-- Users can upsert their own record
DROP POLICY IF EXISTS "Users can insert their own points" ON public.cashback_points;
CREATE POLICY "Users can insert their own points"
ON public.cashback_points FOR INSERT
TO authenticated
WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can update their own points" ON public.cashback_points;
CREATE POLICY "Users can update their own points"
ON public.cashback_points FOR UPDATE
TO authenticated
USING (auth.uid() = user_id);

-- ============ 20260304030826_0b12a3d0-de60-4703-aa9e-93e9315abac2.sql ============

-- 1. Category multipliers (admin-configurable)
CREATE TABLE IF NOT EXISTS public.category_multipliers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  category_name text NOT NULL UNIQUE,
  points_per_real integer NOT NULL DEFAULT 10,
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.category_multipliers ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Anyone authenticated can view multipliers" ON public.category_multipliers;
CREATE POLICY "Anyone authenticated can view multipliers" ON public.category_multipliers
FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "Admins can manage multipliers" ON public.category_multipliers;
CREATE POLICY "Admins can manage multipliers" ON public.category_multipliers
FOR ALL TO authenticated USING (public.has_role(auth.uid(), 'admin'));

-- Seed default multipliers
INSERT INTO public.category_multipliers (category_name, points_per_real) VALUES
  ('Ovos Caipira', 15),
  ('Produtos da Roça', 12),
  ('Frango Caipira', 10),
  ('Carne Suína', 10),
  ('Polpas Naturais', 10),
  ('Carne Bovina', 8)
ON CONFLICT (category_name) DO NOTHING;

-- 2. Monthly points tracking (for monthly ranking reset)
CREATE TABLE IF NOT EXISTS public.farm_points_monthly (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL,
  display_name text,
  points integer NOT NULL DEFAULT 0,
  month integer NOT NULL,
  year integer NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(user_id, month, year)
);
ALTER TABLE public.farm_points_monthly ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Anyone authenticated can view monthly ranking" ON public.farm_points_monthly;
CREATE POLICY "Anyone authenticated can view monthly ranking" ON public.farm_points_monthly
FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "Users can insert own monthly points" ON public.farm_points_monthly;
CREATE POLICY "Users can insert own monthly points" ON public.farm_points_monthly
FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can update own monthly points" ON public.farm_points_monthly;
CREATE POLICY "Users can update own monthly points" ON public.farm_points_monthly
FOR UPDATE TO authenticated USING (auth.uid() = user_id);

-- 3. Weekly missions definitions (admin-managed)
CREATE TABLE IF NOT EXISTS public.weekly_missions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  title text NOT NULL,
  description text NOT NULL,
  reward_points integer NOT NULL,
  mission_type text NOT NULL, -- 'consecutive_purchase', 'spend_amount', 'combo', 'referral'
  target_value jsonb NOT NULL DEFAULT '{}', -- e.g. {"category":"Ovos Caipira","weeks":2} or {"min_amount":120}
  week_start date NOT NULL,
  week_end date NOT NULL,
  active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.weekly_missions ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Anyone authenticated can view active missions" ON public.weekly_missions;
CREATE POLICY "Anyone authenticated can view active missions" ON public.weekly_missions
FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "Admins can manage missions" ON public.weekly_missions;
CREATE POLICY "Admins can manage missions" ON public.weekly_missions
FOR ALL TO authenticated USING (public.has_role(auth.uid(), 'admin'));

-- 4. User mission progress
CREATE TABLE IF NOT EXISTS public.user_mission_progress (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL,
  mission_id uuid NOT NULL REFERENCES public.weekly_missions(id) ON DELETE CASCADE,
  progress integer NOT NULL DEFAULT 0,
  target integer NOT NULL DEFAULT 1,
  completed boolean NOT NULL DEFAULT false,
  completed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(user_id, mission_id)
);
ALTER TABLE public.user_mission_progress ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view own mission progress" ON public.user_mission_progress;
CREATE POLICY "Users can view own mission progress" ON public.user_mission_progress
FOR SELECT TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can insert own mission progress" ON public.user_mission_progress;
CREATE POLICY "Users can insert own mission progress" ON public.user_mission_progress
FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can update own mission progress" ON public.user_mission_progress;
CREATE POLICY "Users can update own mission progress" ON public.user_mission_progress
FOR UPDATE TO authenticated USING (auth.uid() = user_id);

-- 5. Referrals system
CREATE TABLE IF NOT EXISTS public.referrals (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  referrer_id uuid NOT NULL,
  referred_user_id uuid,
  referred_email text,
  referral_code text NOT NULL,
  status text NOT NULL DEFAULT 'pending', -- 'pending', 'registered', 'first_purchase', 'second_purchase'
  points_awarded integer NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.referrals ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view own referrals" ON public.referrals;
CREATE POLICY "Users can view own referrals" ON public.referrals
FOR SELECT TO authenticated USING (auth.uid() = referrer_id);

DROP POLICY IF EXISTS "Users can insert own referrals" ON public.referrals;
CREATE POLICY "Users can insert own referrals" ON public.referrals
FOR INSERT TO authenticated WITH CHECK (auth.uid() = referrer_id);

DROP POLICY IF EXISTS "Users can update own referrals" ON public.referrals;
CREATE POLICY "Users can update own referrals" ON public.referrals
FOR UPDATE TO authenticated USING (auth.uid() = referrer_id);

-- 6. Special events (admin-configurable)
CREATE TABLE IF NOT EXISTS public.special_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  title text NOT NULL,
  description text NOT NULL,
  event_type text NOT NULL, -- 'double_points', 'combo_bonus', 'monthly_challenge'
  config jsonb NOT NULL DEFAULT '{}', -- e.g. {"category":"Ovos Caipira","multiplier":2,"start_hour":14,"end_hour":16}
  bonus_points integer DEFAULT 0,
  target_points integer DEFAULT 0, -- for monthly challenge
  start_date timestamptz NOT NULL,
  end_date timestamptz NOT NULL,
  active boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.special_events ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Anyone authenticated can view active events" ON public.special_events;
CREATE POLICY "Anyone authenticated can view active events" ON public.special_events
FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "Admins can manage events" ON public.special_events;
CREATE POLICY "Admins can manage events" ON public.special_events
FOR ALL TO authenticated USING (public.has_role(auth.uid(), 'admin'));

-- 7. Add referral_code to profiles
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS referral_code text UNIQUE;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS referred_by uuid;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS total_points integer NOT NULL DEFAULT 0;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS available_cashback numeric NOT NULL DEFAULT 0;

-- Generate referral codes for existing profiles
UPDATE public.profiles SET referral_code = upper(substring(md5(random()::text) from 1 for 8)) WHERE referral_code IS NULL;

-- Function to generate referral code on new profile
CREATE OR REPLACE FUNCTION public.generate_referral_code()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.referral_code IS NULL THEN
    NEW.referral_code := upper(substring(md5(random()::text || NEW.user_id::text) from 1 for 8));
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS set_referral_code ON public.profiles;
CREATE TRIGGER set_referral_code
BEFORE INSERT ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.generate_referral_code();

-- Seed sample weekly missions for current week
DO $seed$ BEGIN IF NOT EXISTS (SELECT 1 FROM public.weekly_missions) THEN
INSERT INTO public.weekly_missions (title, description, reward_points, mission_type, target_value, week_start, week_end) VALUES
  ('Compre ovos 2 semanas seguidas', 'Compre ovos caipira por 2 semanas consecutivas', 2000, 'consecutive_purchase', '{"category":"Ovos Caipira","weeks":2}', date_trunc('week', now())::date, (date_trunc('week', now()) + interval '6 days')::date),
  ('Compra acima de R$120', 'Faça uma compra acima de R$120 esta semana', 3000, 'spend_amount', '{"min_amount":120}', date_trunc('week', now())::date, (date_trunc('week', now()) + interval '6 days')::date),
  ('Combo Roça + Carne', 'Compre 1 produto da roça e 1 carne na mesma semana', 4000, 'combo', '{"categories":["Produtos da Roça","Frango Caipira"]}', date_trunc('week', now())::date, (date_trunc('week', now()) + interval '6 days')::date),
  ('Indique 1 amigo', 'Indique um novo cliente que faça uma compra', 5000, 'referral', '{"count":1}', date_trunc('week', now())::date, (date_trunc('week', now()) + interval '6 days')::date);
END IF; END $seed$;

-- ============ 20260305044228_eafbd8b6-214e-4483-8241-f6b4b06110a9.sql ============

-- Add address and user_type fields to profiles
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS endereco text;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS cep text;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS cidade text;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS ponto_referencia text;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS user_type text NOT NULL DEFAULT 'cliente';

-- Partner profiles table for extended partner data
CREATE TABLE IF NOT EXISTS public.partner_profiles (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL UNIQUE,
  nome_completo text NOT NULL,
  cpf_cnpj text NOT NULL,
  endereco text NOT NULL,
  ponto_referencia text,
  nome_estabelecimento text NOT NULL,
  seguimento text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.partner_profiles ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view own partner profile" ON public.partner_profiles;
CREATE POLICY "Users can view own partner profile" ON public.partner_profiles
  FOR SELECT USING (auth.uid() = user_id);
DROP POLICY IF EXISTS "Users can insert own partner profile" ON public.partner_profiles;
CREATE POLICY "Users can insert own partner profile" ON public.partner_profiles
  FOR INSERT WITH CHECK (auth.uid() = user_id);
DROP POLICY IF EXISTS "Users can update own partner profile" ON public.partner_profiles;
CREATE POLICY "Users can update own partner profile" ON public.partner_profiles
  FOR UPDATE USING (auth.uid() = user_id);

-- Add partner price column to produtos
ALTER TABLE public.produtos ADD COLUMN IF NOT EXISTS preco_parceiro numeric;

-- Trigger for updated_at on partner_profiles
DROP TRIGGER IF EXISTS update_partner_profiles_updated_at ON public.partner_profiles;
CREATE TRIGGER update_partner_profiles_updated_at
  BEFORE UPDATE ON public.partner_profiles
  FOR EACH ROW
  EXECUTE FUNCTION update_updated_at_column();

-- ============ 20260307041506_e6cb20ac-8ea5-4066-aac9-594fb450a1e2.sql ============
-- Allow admins to view all profiles
DROP POLICY IF EXISTS "Admins can view all profiles" ON public.profiles;
CREATE POLICY "Admins can view all profiles"
ON public.profiles
FOR SELECT
USING (public.has_role(auth.uid(), 'admin'));

-- Enable realtime for profiles table
DO $pub$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_publication_tables WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'profiles') THEN ALTER PUBLICATION supabase_realtime ADD TABLE public.profiles; END IF; END $pub$;

-- ============ 20260308132924_5e1ef54c-53a7-4ada-be39-6ef47cc340dd.sql ============

-- Create partner_requests table
CREATE TABLE IF NOT EXISTS public.partner_requests (
  id UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  user_id UUID NOT NULL,
  nome_completo TEXT NOT NULL,
  whatsapp TEXT NOT NULL,
  cidade TEXT NOT NULL,
  quantidade_media TEXT NOT NULL,
  finalidade TEXT NOT NULL DEFAULT 'consumo',
  status TEXT NOT NULL DEFAULT 'pendente',
  created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT now(),
  updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT now()
);

-- Enable RLS
ALTER TABLE public.partner_requests ENABLE ROW LEVEL SECURITY;

-- Users can insert their own requests
DROP POLICY IF EXISTS "Users can insert own partner requests" ON public.partner_requests;
CREATE POLICY "Users can insert own partner requests"
  ON public.partner_requests FOR INSERT TO authenticated
  WITH CHECK (auth.uid() = user_id);

-- Users can view their own requests
DROP POLICY IF EXISTS "Users can view own partner requests" ON public.partner_requests;
CREATE POLICY "Users can view own partner requests"
  ON public.partner_requests FOR SELECT TO authenticated
  USING (auth.uid() = user_id);

-- Admins can view all requests
DROP POLICY IF EXISTS "Admins can view all partner requests" ON public.partner_requests;
CREATE POLICY "Admins can view all partner requests"
  ON public.partner_requests FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(), 'admin'));

-- Admins can update requests (approve/reject)
DROP POLICY IF EXISTS "Admins can update partner requests" ON public.partner_requests;
CREATE POLICY "Admins can update partner requests"
  ON public.partner_requests FOR UPDATE TO authenticated
  USING (public.has_role(auth.uid(), 'admin'));

-- Admins can update profiles (to change user_type)
DROP POLICY IF EXISTS "Admins can update all profiles" ON public.profiles;
CREATE POLICY "Admins can update all profiles"
  ON public.profiles FOR UPDATE TO authenticated
  USING (public.has_role(auth.uid(), 'admin'));

-- Add unit_type column to produtos for weight/units
ALTER TABLE public.produtos ADD COLUMN IF NOT EXISTS unit_type TEXT NOT NULL DEFAULT 'unidade';

-- ============ 20260308132953_03939e76-9890-4f0f-be63-6beb1145badd.sql ============

-- Add unique constraint for push_subscriptions upsert
CREATE UNIQUE INDEX IF NOT EXISTS push_subscriptions_user_endpoint_unique ON public.push_subscriptions (user_id, endpoint);

-- ============ 20260308135522_c44d82fa-3e38-4229-a8c2-0567a2c7e2fa.sql ============

-- Allow users to update their own push subscriptions (needed for upsert)
DROP POLICY IF EXISTS "Users can update their own subscriptions" ON public.push_subscriptions;
CREATE POLICY "Users can update their own subscriptions"
  ON public.push_subscriptions FOR UPDATE TO authenticated
  USING (auth.uid() = user_id);

-- Add endereco and cep columns to partner_requests
ALTER TABLE public.partner_requests ADD COLUMN IF NOT EXISTS endereco TEXT;
ALTER TABLE public.partner_requests ADD COLUMN IF NOT EXISTS cep TEXT;

-- Allow admins to delete partner_requests
DROP POLICY IF EXISTS "Admins can delete partner requests" ON public.partner_requests;
CREATE POLICY "Admins can delete partner requests"
  ON public.partner_requests FOR DELETE TO authenticated
  USING (public.has_role(auth.uid(), 'admin'));

-- Allow admins to view purchase_history for dashboard
DROP POLICY IF EXISTS "Admins can view all purchases" ON public.purchase_history;
CREATE POLICY "Admins can view all purchases"
  ON public.purchase_history FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(), 'admin'));

-- ============ 20260308144210_0266d7cf-3f6f-4e66-a8cc-d2969da6ee0c.sql ============

ALTER TABLE public.produtos 
ADD COLUMN IF NOT EXISTS visivel_cliente boolean NOT NULL DEFAULT true,
ADD COLUMN IF NOT EXISTS visivel_parceiro boolean NOT NULL DEFAULT true;

-- ============ 20260308155319_6d061ef6-27b4-4026-b4ac-a6d85a94781d.sql ============
ALTER TABLE public.produtos ADD COLUMN IF NOT EXISTS sort_order integer NOT NULL DEFAULT 0;
-- ============ 20260308165949_2edbb12a-32fd-431a-8ea9-d7f0fb346806.sql ============

CREATE TABLE IF NOT EXISTS public.support_tickets (
  id UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  user_id UUID NOT NULL,
  type TEXT NOT NULL DEFAULT 'sugestao',
  subject TEXT NOT NULL,
  message TEXT NOT NULL,
  image_url TEXT,
  status TEXT NOT NULL DEFAULT 'aberto',
  admin_response TEXT,
  created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT now(),
  updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT now()
);

ALTER TABLE public.support_tickets ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can insert own tickets" ON public.support_tickets;
CREATE POLICY "Users can insert own tickets" ON public.support_tickets
  FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can view own tickets" ON public.support_tickets;
CREATE POLICY "Users can view own tickets" ON public.support_tickets
  FOR SELECT TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Admins can view all tickets" ON public.support_tickets;
CREATE POLICY "Admins can view all tickets" ON public.support_tickets
  FOR SELECT TO authenticated USING (public.has_role(auth.uid(), 'admin'));

DROP POLICY IF EXISTS "Admins can update all tickets" ON public.support_tickets;
CREATE POLICY "Admins can update all tickets" ON public.support_tickets
  FOR UPDATE TO authenticated USING (public.has_role(auth.uid(), 'admin'));

-- Storage bucket for support images
INSERT INTO storage.buckets (id, name, public) VALUES ('support-images', 'support-images', true) ON CONFLICT (id) DO NOTHING;

DROP POLICY IF EXISTS "Users can upload support images" ON storage.objects;
CREATE POLICY "Users can upload support images" ON storage.objects
  FOR INSERT TO authenticated WITH CHECK (bucket_id = 'support-images');

DROP POLICY IF EXISTS "Anyone can view support images" ON storage.objects;
CREATE POLICY "Anyone can view support images" ON storage.objects
  FOR SELECT USING (bucket_id = 'support-images');

-- ============ 20260308193005_0e409704-aa79-4f42-ba9f-e37bc1909faa.sql ============

CREATE TABLE IF NOT EXISTS public.admin_requests (
  id UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  user_id UUID NOT NULL,
  display_name TEXT NOT NULL,
  email TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'pendente',
  created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT now(),
  updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT now()
);

ALTER TABLE public.admin_requests ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can insert own admin requests" ON public.admin_requests;
CREATE POLICY "Users can insert own admin requests" ON public.admin_requests
  FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can view own admin requests" ON public.admin_requests;
CREATE POLICY "Users can view own admin requests" ON public.admin_requests
  FOR SELECT TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Admins can view all admin requests" ON public.admin_requests;
CREATE POLICY "Admins can view all admin requests" ON public.admin_requests
  FOR SELECT TO authenticated USING (public.has_role(auth.uid(), 'admin'));

DROP POLICY IF EXISTS "Admins can update admin requests" ON public.admin_requests;
CREATE POLICY "Admins can update admin requests" ON public.admin_requests
  FOR UPDATE TO authenticated USING (public.has_role(auth.uid(), 'admin'));

DROP POLICY IF EXISTS "Admins can delete admin requests" ON public.admin_requests;
CREATE POLICY "Admins can delete admin requests" ON public.admin_requests
  FOR DELETE TO authenticated USING (public.has_role(auth.uid(), 'admin'));

-- ============ 20260308193302_62b0e7d4-e585-4f18-8643-38e377f81d9e.sql ============

DROP POLICY IF EXISTS "Admins can insert roles" ON public.user_roles;
CREATE POLICY "Admins can insert roles" ON public.user_roles
  FOR INSERT TO authenticated WITH CHECK (public.has_role(auth.uid(), 'admin'));

-- ============ 20260308203733_2f0af10f-afa1-48f7-aef8-e227d0663f29.sql ============

-- Fix ALL RLS policies: change from RESTRICTIVE to PERMISSIVE
-- The issue is that restrictive policies without any permissive policy deny everything

-- ====== admin_requests ======
DROP POLICY IF EXISTS "Users can insert own admin requests" ON public.admin_requests;
DROP POLICY IF EXISTS "Users can insert own admin requests" ON public.admin_requests;
CREATE POLICY "Users can insert own admin requests" ON public.admin_requests FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can view own admin requests" ON public.admin_requests;
DROP POLICY IF EXISTS "Users can view own admin requests" ON public.admin_requests;
CREATE POLICY "Users can view own admin requests" ON public.admin_requests FOR SELECT TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Admins can view all admin requests" ON public.admin_requests;
DROP POLICY IF EXISTS "Admins can view all admin requests" ON public.admin_requests;
CREATE POLICY "Admins can view all admin requests" ON public.admin_requests FOR SELECT TO authenticated USING (has_role(auth.uid(), 'admin'::app_role));

DROP POLICY IF EXISTS "Admins can update admin requests" ON public.admin_requests;
DROP POLICY IF EXISTS "Admins can update admin requests" ON public.admin_requests;
CREATE POLICY "Admins can update admin requests" ON public.admin_requests FOR UPDATE TO authenticated USING (has_role(auth.uid(), 'admin'::app_role));

DROP POLICY IF EXISTS "Admins can delete admin requests" ON public.admin_requests;
DROP POLICY IF EXISTS "Admins can delete admin requests" ON public.admin_requests;
CREATE POLICY "Admins can delete admin requests" ON public.admin_requests FOR DELETE TO authenticated USING (has_role(auth.uid(), 'admin'::app_role));

-- ====== push_subscriptions ======
DROP POLICY IF EXISTS "Users can insert their own subscriptions" ON public.push_subscriptions;
DROP POLICY IF EXISTS "Users can insert their own subscriptions" ON public.push_subscriptions;
CREATE POLICY "Users can insert their own subscriptions" ON public.push_subscriptions FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can view their own subscriptions" ON public.push_subscriptions;
DROP POLICY IF EXISTS "Users can view their own subscriptions" ON public.push_subscriptions;
CREATE POLICY "Users can view their own subscriptions" ON public.push_subscriptions FOR SELECT TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can update their own subscriptions" ON public.push_subscriptions;
DROP POLICY IF EXISTS "Users can update their own subscriptions" ON public.push_subscriptions;
CREATE POLICY "Users can update their own subscriptions" ON public.push_subscriptions FOR UPDATE TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can delete their own subscriptions" ON public.push_subscriptions;
DROP POLICY IF EXISTS "Users can delete their own subscriptions" ON public.push_subscriptions;
CREATE POLICY "Users can delete their own subscriptions" ON public.push_subscriptions FOR DELETE TO authenticated USING (auth.uid() = user_id);

-- ====== notifications ======
DROP POLICY IF EXISTS "Users can view their own notifications" ON public.notifications;
DROP POLICY IF EXISTS "Users can view their own notifications" ON public.notifications;
CREATE POLICY "Users can view their own notifications" ON public.notifications FOR SELECT TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can update their own notifications" ON public.notifications;
DROP POLICY IF EXISTS "Users can update their own notifications" ON public.notifications;
CREATE POLICY "Users can update their own notifications" ON public.notifications FOR UPDATE TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Admins can insert notifications" ON public.notifications;
DROP POLICY IF EXISTS "Admins can insert notifications" ON public.notifications;
CREATE POLICY "Admins can insert notifications" ON public.notifications FOR INSERT TO authenticated WITH CHECK (has_role(auth.uid(), 'admin'::app_role));

-- ====== profiles ======
DROP POLICY IF EXISTS "Users can view their own profile" ON public.profiles;
DROP POLICY IF EXISTS "Users can view their own profile" ON public.profiles;
CREATE POLICY "Users can view their own profile" ON public.profiles FOR SELECT TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can insert their own profile" ON public.profiles;
DROP POLICY IF EXISTS "Users can insert their own profile" ON public.profiles;
CREATE POLICY "Users can insert their own profile" ON public.profiles FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can update their own profile" ON public.profiles;
DROP POLICY IF EXISTS "Users can update their own profile" ON public.profiles;
CREATE POLICY "Users can update their own profile" ON public.profiles FOR UPDATE TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Admins can view all profiles" ON public.profiles;
DROP POLICY IF EXISTS "Admins can view all profiles" ON public.profiles;
CREATE POLICY "Admins can view all profiles" ON public.profiles FOR SELECT TO authenticated USING (has_role(auth.uid(), 'admin'::app_role));

DROP POLICY IF EXISTS "Admins can update all profiles" ON public.profiles;
DROP POLICY IF EXISTS "Admins can update all profiles" ON public.profiles;
CREATE POLICY "Admins can update all profiles" ON public.profiles FOR UPDATE TO authenticated USING (has_role(auth.uid(), 'admin'::app_role));

-- ====== produtos ======
DROP POLICY IF EXISTS "Authenticated users can view products" ON public.produtos;
DROP POLICY IF EXISTS "Authenticated users can view products" ON public.produtos;
CREATE POLICY "Authenticated users can view products" ON public.produtos FOR SELECT TO authenticated USING (auth.uid() IS NOT NULL);

DROP POLICY IF EXISTS "Admins can insert products" ON public.produtos;
DROP POLICY IF EXISTS "Admins can insert products" ON public.produtos;
CREATE POLICY "Admins can insert products" ON public.produtos FOR INSERT TO authenticated WITH CHECK (has_role(auth.uid(), 'admin'::app_role));

DROP POLICY IF EXISTS "Admins can update products" ON public.produtos;
DROP POLICY IF EXISTS "Admins can update products" ON public.produtos;
CREATE POLICY "Admins can update products" ON public.produtos FOR UPDATE TO authenticated USING (has_role(auth.uid(), 'admin'::app_role));

DROP POLICY IF EXISTS "Admins can delete products" ON public.produtos;
DROP POLICY IF EXISTS "Admins can delete products" ON public.produtos;
CREATE POLICY "Admins can delete products" ON public.produtos FOR DELETE TO authenticated USING (has_role(auth.uid(), 'admin'::app_role));

-- ====== purchase_history ======
DROP POLICY IF EXISTS "Users can view their own purchases" ON public.purchase_history;
DROP POLICY IF EXISTS "Users can view their own purchases" ON public.purchase_history;
CREATE POLICY "Users can view their own purchases" ON public.purchase_history FOR SELECT TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can insert their own purchases" ON public.purchase_history;
DROP POLICY IF EXISTS "Users can insert their own purchases" ON public.purchase_history;
CREATE POLICY "Users can insert their own purchases" ON public.purchase_history FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Admins can view all purchases" ON public.purchase_history;
DROP POLICY IF EXISTS "Admins can view all purchases" ON public.purchase_history;
CREATE POLICY "Admins can view all purchases" ON public.purchase_history FOR SELECT TO authenticated USING (has_role(auth.uid(), 'admin'::app_role));

-- ====== partner_requests ======
DROP POLICY IF EXISTS "Users can insert own partner requests" ON public.partner_requests;
DROP POLICY IF EXISTS "Users can insert own partner requests" ON public.partner_requests;
CREATE POLICY "Users can insert own partner requests" ON public.partner_requests FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can view own partner requests" ON public.partner_requests;
DROP POLICY IF EXISTS "Users can view own partner requests" ON public.partner_requests;
CREATE POLICY "Users can view own partner requests" ON public.partner_requests FOR SELECT TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Admins can view all partner requests" ON public.partner_requests;
DROP POLICY IF EXISTS "Admins can view all partner requests" ON public.partner_requests;
CREATE POLICY "Admins can view all partner requests" ON public.partner_requests FOR SELECT TO authenticated USING (has_role(auth.uid(), 'admin'::app_role));

DROP POLICY IF EXISTS "Admins can update partner requests" ON public.partner_requests;
DROP POLICY IF EXISTS "Admins can update partner requests" ON public.partner_requests;
CREATE POLICY "Admins can update partner requests" ON public.partner_requests FOR UPDATE TO authenticated USING (has_role(auth.uid(), 'admin'::app_role));

DROP POLICY IF EXISTS "Admins can delete partner requests" ON public.partner_requests;
DROP POLICY IF EXISTS "Admins can delete partner requests" ON public.partner_requests;
CREATE POLICY "Admins can delete partner requests" ON public.partner_requests FOR DELETE TO authenticated USING (has_role(auth.uid(), 'admin'::app_role));

-- ====== partner_profiles ======
DROP POLICY IF EXISTS "Users can insert own partner profile" ON public.partner_profiles;
DROP POLICY IF EXISTS "Users can insert own partner profile" ON public.partner_profiles;
CREATE POLICY "Users can insert own partner profile" ON public.partner_profiles FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can view own partner profile" ON public.partner_profiles;
DROP POLICY IF EXISTS "Users can view own partner profile" ON public.partner_profiles;
CREATE POLICY "Users can view own partner profile" ON public.partner_profiles FOR SELECT TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can update own partner profile" ON public.partner_profiles;
DROP POLICY IF EXISTS "Users can update own partner profile" ON public.partner_profiles;
CREATE POLICY "Users can update own partner profile" ON public.partner_profiles FOR UPDATE TO authenticated USING (auth.uid() = user_id);

-- ====== support_tickets ======
DROP POLICY IF EXISTS "Users can insert own tickets" ON public.support_tickets;
DROP POLICY IF EXISTS "Users can insert own tickets" ON public.support_tickets;
CREATE POLICY "Users can insert own tickets" ON public.support_tickets FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can view own tickets" ON public.support_tickets;
DROP POLICY IF EXISTS "Users can view own tickets" ON public.support_tickets;
CREATE POLICY "Users can view own tickets" ON public.support_tickets FOR SELECT TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Admins can view all tickets" ON public.support_tickets;
DROP POLICY IF EXISTS "Admins can view all tickets" ON public.support_tickets;
CREATE POLICY "Admins can view all tickets" ON public.support_tickets FOR SELECT TO authenticated USING (has_role(auth.uid(), 'admin'::app_role));

DROP POLICY IF EXISTS "Admins can update all tickets" ON public.support_tickets;
DROP POLICY IF EXISTS "Admins can update all tickets" ON public.support_tickets;
CREATE POLICY "Admins can update all tickets" ON public.support_tickets FOR UPDATE TO authenticated USING (has_role(auth.uid(), 'admin'::app_role));

-- ====== cashback_points ======
DROP POLICY IF EXISTS "Authenticated users can view ranking" ON public.cashback_points;
DROP POLICY IF EXISTS "Authenticated users can view ranking" ON public.cashback_points;
CREATE POLICY "Authenticated users can view ranking" ON public.cashback_points FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "Users can insert their own points" ON public.cashback_points;
DROP POLICY IF EXISTS "Users can insert their own points" ON public.cashback_points;
CREATE POLICY "Users can insert their own points" ON public.cashback_points FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can update their own points" ON public.cashback_points;
DROP POLICY IF EXISTS "Users can update their own points" ON public.cashback_points;
CREATE POLICY "Users can update their own points" ON public.cashback_points FOR UPDATE TO authenticated USING (auth.uid() = user_id);

-- ====== farm_points_monthly ======
DROP POLICY IF EXISTS "Anyone authenticated can view monthly ranking" ON public.farm_points_monthly;
DROP POLICY IF EXISTS "Anyone authenticated can view monthly ranking" ON public.farm_points_monthly;
CREATE POLICY "Anyone authenticated can view monthly ranking" ON public.farm_points_monthly FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "Users can insert own monthly points" ON public.farm_points_monthly;
DROP POLICY IF EXISTS "Users can insert own monthly points" ON public.farm_points_monthly;
CREATE POLICY "Users can insert own monthly points" ON public.farm_points_monthly FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can update own monthly points" ON public.farm_points_monthly;
DROP POLICY IF EXISTS "Users can update own monthly points" ON public.farm_points_monthly;
CREATE POLICY "Users can update own monthly points" ON public.farm_points_monthly FOR UPDATE TO authenticated USING (auth.uid() = user_id);

-- ====== referrals ======
DROP POLICY IF EXISTS "Users can insert own referrals" ON public.referrals;
DROP POLICY IF EXISTS "Users can insert own referrals" ON public.referrals;
CREATE POLICY "Users can insert own referrals" ON public.referrals FOR INSERT TO authenticated WITH CHECK (auth.uid() = referrer_id);

DROP POLICY IF EXISTS "Users can view own referrals" ON public.referrals;
DROP POLICY IF EXISTS "Users can view own referrals" ON public.referrals;
CREATE POLICY "Users can view own referrals" ON public.referrals FOR SELECT TO authenticated USING (auth.uid() = referrer_id);

DROP POLICY IF EXISTS "Users can update own referrals" ON public.referrals;
DROP POLICY IF EXISTS "Users can update own referrals" ON public.referrals;
CREATE POLICY "Users can update own referrals" ON public.referrals FOR UPDATE TO authenticated USING (auth.uid() = referrer_id);

-- ====== category_multipliers ======
DROP POLICY IF EXISTS "Anyone authenticated can view multipliers" ON public.category_multipliers;
DROP POLICY IF EXISTS "Anyone authenticated can view multipliers" ON public.category_multipliers;
CREATE POLICY "Anyone authenticated can view multipliers" ON public.category_multipliers FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "Admins can manage multipliers" ON public.category_multipliers;
DROP POLICY IF EXISTS "Admins can manage multipliers" ON public.category_multipliers;
CREATE POLICY "Admins can manage multipliers" ON public.category_multipliers FOR ALL TO authenticated USING (has_role(auth.uid(), 'admin'::app_role));

-- ====== special_events ======
DROP POLICY IF EXISTS "Anyone authenticated can view active events" ON public.special_events;
DROP POLICY IF EXISTS "Anyone authenticated can view active events" ON public.special_events;
CREATE POLICY "Anyone authenticated can view active events" ON public.special_events FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "Admins can manage events" ON public.special_events;
DROP POLICY IF EXISTS "Admins can manage events" ON public.special_events;
CREATE POLICY "Admins can manage events" ON public.special_events FOR ALL TO authenticated USING (has_role(auth.uid(), 'admin'::app_role));

-- ====== weekly_missions ======
DROP POLICY IF EXISTS "Anyone authenticated can view active missions" ON public.weekly_missions;
DROP POLICY IF EXISTS "Anyone authenticated can view active missions" ON public.weekly_missions;
CREATE POLICY "Anyone authenticated can view active missions" ON public.weekly_missions FOR SELECT TO authenticated USING (true);

DROP POLICY IF EXISTS "Admins can manage missions" ON public.weekly_missions;
DROP POLICY IF EXISTS "Admins can manage missions" ON public.weekly_missions;
CREATE POLICY "Admins can manage missions" ON public.weekly_missions FOR ALL TO authenticated USING (has_role(auth.uid(), 'admin'::app_role));

-- ====== user_mission_progress ======
DROP POLICY IF EXISTS "Users can insert own mission progress" ON public.user_mission_progress;
DROP POLICY IF EXISTS "Users can insert own mission progress" ON public.user_mission_progress;
CREATE POLICY "Users can insert own mission progress" ON public.user_mission_progress FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can view own mission progress" ON public.user_mission_progress;
DROP POLICY IF EXISTS "Users can view own mission progress" ON public.user_mission_progress;
CREATE POLICY "Users can view own mission progress" ON public.user_mission_progress FOR SELECT TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can update own mission progress" ON public.user_mission_progress;
DROP POLICY IF EXISTS "Users can update own mission progress" ON public.user_mission_progress;
CREATE POLICY "Users can update own mission progress" ON public.user_mission_progress FOR UPDATE TO authenticated USING (auth.uid() = user_id);

-- ====== user_roles ======
DROP POLICY IF EXISTS "Users can view their own roles" ON public.user_roles;
DROP POLICY IF EXISTS "Users can view their own roles" ON public.user_roles;
CREATE POLICY "Users can view their own roles" ON public.user_roles FOR SELECT TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Admins can view all roles" ON public.user_roles;
DROP POLICY IF EXISTS "Admins can view all roles" ON public.user_roles;
CREATE POLICY "Admins can view all roles" ON public.user_roles FOR SELECT TO authenticated USING (has_role(auth.uid(), 'admin'::app_role));

DROP POLICY IF EXISTS "Admins can insert roles" ON public.user_roles;
DROP POLICY IF EXISTS "Admins can insert roles" ON public.user_roles;
CREATE POLICY "Admins can insert roles" ON public.user_roles FOR INSERT TO authenticated WITH CHECK (has_role(auth.uid(), 'admin'::app_role));

-- ====== user_subscriptions ======
DROP POLICY IF EXISTS "Users can view their own subscription" ON public.user_subscriptions;
DROP POLICY IF EXISTS "Users can view their own subscription" ON public.user_subscriptions;
CREATE POLICY "Users can view their own subscription" ON public.user_subscriptions FOR SELECT TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can insert their own subscription" ON public.user_subscriptions;
DROP POLICY IF EXISTS "Users can insert their own subscription" ON public.user_subscriptions;
CREATE POLICY "Users can insert their own subscription" ON public.user_subscriptions FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can update their own subscription" ON public.user_subscriptions;
DROP POLICY IF EXISTS "Users can update their own subscription" ON public.user_subscriptions;
CREATE POLICY "Users can update their own subscription" ON public.user_subscriptions FOR UPDATE TO authenticated USING (auth.uid() = user_id);

-- ============ 20260308210109_714975c7-a952-4057-ab37-8f72537eebf3.sql ============

-- Allow admins to delete user_roles (for revoking admin access)
DROP POLICY IF EXISTS "Admins can delete roles" ON public.user_roles;
CREATE POLICY "Admins can delete roles"
ON public.user_roles
FOR DELETE
TO authenticated
USING (has_role(auth.uid(), 'admin'::app_role));

-- Allow admins to update user_roles
DROP POLICY IF EXISTS "Admins can update roles" ON public.user_roles;
CREATE POLICY "Admins can update roles"
ON public.user_roles
FOR UPDATE
TO authenticated
USING (has_role(auth.uid(), 'admin'::app_role));

-- ============ 20260716000000_recanto_updates.sql ============
-- Add whatsapp column to profiles
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS whatsapp TEXT;

-- Update the handle_new_user trigger to include whatsapp and auto-admin logic
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS TRIGGER AS $$
BEGIN
  INSERT INTO public.profiles (user_id, display_name, whatsapp)
  VALUES (
    NEW.id, 
    COALESCE(NEW.raw_user_meta_data->>'display_name', split_part(NEW.email, '@', 1)),
    NEW.raw_user_meta_data->>'whatsapp'
  );
  
  -- Create welcome notification
  INSERT INTO public.notifications (user_id, title, message)
  VALUES (NEW.id, '🌿 Bem-vindo ao Recanto das Flores!', 'Seja bem-vindo! Explore nossos produtos frescos direto da granja para sua mesa. Aproveite nossas ofertas e assinaturas!');

  -- Auto-assign admin role to specific emails
  IF NEW.email IN ('hudsonraonefotografia@gmail.com', 'joanadaarcjesuscosta@gmail.com') THEN
    INSERT INTO public.user_roles (user_id, role) VALUES (NEW.id, 'admin')
    ON CONFLICT (user_id, role) DO NOTHING;
  END IF;
  
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

-- ============ 20261118000000_notifications_realtime.sql ============
-- Habilita realtime para notificações (sino do app atualiza na hora)
-- e para purchase_history (banner de rastreamento do pedido)
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_publication_tables
    WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'notifications'
  ) THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.notifications;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_publication_tables
    WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'purchase_history'
  ) THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.purchase_history;
  END IF;
END $$;

-- ============ 20261118000001_notifications_push_tables.sql ============
-- Estrutura de notificações (sino do app) e push (barra de notificações)
-- Idempotente: pode ser executada mais de uma vez.

-- ====== notifications ======
CREATE TABLE IF NOT EXISTS public.notifications (
  id UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  title TEXT NOT NULL,
  message TEXT NOT NULL,
  read BOOLEAN NOT NULL DEFAULT false,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS notifications_user_created_idx
  ON public.notifications (user_id, created_at DESC);

ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view their own notifications" ON public.notifications;
DROP POLICY IF EXISTS "Users can view their own notifications" ON public.notifications;
CREATE POLICY "Users can view their own notifications" ON public.notifications
  FOR SELECT TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can update their own notifications" ON public.notifications;
DROP POLICY IF EXISTS "Users can update their own notifications" ON public.notifications;
CREATE POLICY "Users can update their own notifications" ON public.notifications
  FOR UPDATE TO authenticated USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Admins can insert notifications" ON public.notifications;
DROP POLICY IF EXISTS "Admins can insert notifications" ON public.notifications;
CREATE POLICY "Admins can insert notifications" ON public.notifications
  FOR INSERT TO authenticated
  WITH CHECK (EXISTS (
    SELECT 1 FROM public.user_roles ur
    WHERE ur.user_id = auth.uid() AND ur.role = 'admin'
  ));

-- ====== push_subscriptions ======
CREATE TABLE IF NOT EXISTS public.push_subscriptions (
  id UUID NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  endpoint TEXT NOT NULL,
  p256dh TEXT NOT NULL,
  auth TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (user_id, endpoint)
);

ALTER TABLE public.push_subscriptions ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view their own subscriptions" ON public.push_subscriptions;
DROP POLICY IF EXISTS "Users can view their own subscriptions" ON public.push_subscriptions;
CREATE POLICY "Users can view their own subscriptions" ON public.push_subscriptions
  FOR SELECT TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can insert their own subscriptions" ON public.push_subscriptions;
DROP POLICY IF EXISTS "Users can insert their own subscriptions" ON public.push_subscriptions;
CREATE POLICY "Users can insert their own subscriptions" ON public.push_subscriptions
  FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can update their own subscriptions" ON public.push_subscriptions;
DROP POLICY IF EXISTS "Users can update their own subscriptions" ON public.push_subscriptions;
CREATE POLICY "Users can update their own subscriptions" ON public.push_subscriptions
  FOR UPDATE TO authenticated USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Users can delete their own subscriptions" ON public.push_subscriptions;
DROP POLICY IF EXISTS "Users can delete their own subscriptions" ON public.push_subscriptions;
CREATE POLICY "Users can delete their own subscriptions" ON public.push_subscriptions
  FOR DELETE TO authenticated USING (auth.uid() = user_id);

-- ====== vapid_keys ======
-- Somente service role (edge functions) acessa; sem policies de propósito.
CREATE TABLE IF NOT EXISTS public.vapid_keys (
  id INTEGER PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  public_key TEXT NOT NULL,
  private_key TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

ALTER TABLE public.vapid_keys ENABLE ROW LEVEL SECURITY;

-- ============ 20261118000002_storage_buckets.sql ============
-- Buckets de Storage usados pelo app (não existiam em produção, então todo upload falhava).
-- Idempotente.

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types) VALUES
  ('produtos', 'produtos', true, 5242880, ARRAY['image/jpeg','image/png','image/webp','image/gif']),
  ('avatars', 'avatars', true, 5242880, ARRAY['image/jpeg','image/png','image/webp']),
  ('support-images', 'support-images', true, 5242880, ARRAY['image/jpeg','image/png','image/webp','image/gif']),
  ('momentos', 'momentos', true, 52428800, ARRAY['image/jpeg','image/png','image/webp','image/gif','video/mp4','video/quicktime','video/webm'])
ON CONFLICT (id) DO UPDATE SET
  public = EXCLUDED.public,
  file_size_limit = EXCLUDED.file_size_limit,
  allowed_mime_types = EXCLUDED.allowed_mime_types;

-- Leitura pública (as URLs são exibidas no app)
DROP POLICY IF EXISTS "Public read app buckets" ON storage.objects;
DROP POLICY IF EXISTS "Public read app buckets" ON storage.objects;
CREATE POLICY "Public read app buckets" ON storage.objects
  FOR SELECT USING (bucket_id IN ('produtos', 'avatars', 'support-images', 'momentos'));

-- produtos: só admin envia/altera/remove
DROP POLICY IF EXISTS "Admins manage produtos images" ON storage.objects;
DROP POLICY IF EXISTS "Admins manage produtos images" ON storage.objects;
CREATE POLICY "Admins manage produtos images" ON storage.objects
  FOR ALL TO authenticated
  USING (bucket_id = 'produtos' AND EXISTS (SELECT 1 FROM public.user_roles ur WHERE ur.user_id = auth.uid() AND ur.role = 'admin'))
  WITH CHECK (bucket_id = 'produtos' AND EXISTS (SELECT 1 FROM public.user_roles ur WHERE ur.user_id = auth.uid() AND ur.role = 'admin'));

-- avatars, support-images, momentos: cada usuário mexe só na própria pasta (<user_id>/arquivo)
DROP POLICY IF EXISTS "Users manage own folder" ON storage.objects;
DROP POLICY IF EXISTS "Users manage own folder" ON storage.objects;
CREATE POLICY "Users manage own folder" ON storage.objects
  FOR ALL TO authenticated
  USING (bucket_id IN ('avatars', 'support-images', 'momentos') AND auth.uid()::text = (storage.foldername(name))[1])
  WITH CHECK (bucket_id IN ('avatars', 'support-images', 'momentos') AND auth.uid()::text = (storage.foldername(name))[1]);

-- Admin pode remover momentos de qualquer usuário (moderação)
DROP POLICY IF EXISTS "Admins delete momentos" ON storage.objects;
DROP POLICY IF EXISTS "Admins delete momentos" ON storage.objects;
CREATE POLICY "Admins delete momentos" ON storage.objects
  FOR DELETE TO authenticated
  USING (bucket_id = 'momentos' AND EXISTS (SELECT 1 FROM public.user_roles ur WHERE ur.user_id = auth.uid() AND ur.role = 'admin'));


-- ============ Tabelas usadas pelo app que nunca tiveram migration ============

-- Colunas de profiles lidas pelos painéis admin
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS email TEXT;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS telefone TEXT;
UPDATE public.profiles p SET email = u.email
  FROM auth.users u WHERE u.id = p.user_id AND p.email IS DISTINCT FROM u.email;

-- Mantém profiles.email preenchido para novos cadastros
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS TRIGGER AS $$
BEGIN
  INSERT INTO public.profiles (user_id, display_name, whatsapp, email)
  VALUES (
    NEW.id,
    COALESCE(NEW.raw_user_meta_data->>'display_name', split_part(NEW.email, '@', 1)),
    NEW.raw_user_meta_data->>'whatsapp',
    NEW.email
  );

  INSERT INTO public.notifications (user_id, title, message)
  VALUES (NEW.id, '🌿 Bem-vindo ao Recanto das Flores!', 'Seja bem-vindo! Explore nossos produtos frescos direto da granja para sua mesa. Aproveite nossas ofertas e assinaturas!');

  IF NEW.email IN ('hudsonraonefotografia@gmail.com', 'joanadaarcjesuscosta@gmail.com') THEN
    INSERT INTO public.user_roles (user_id, role) VALUES (NEW.id, 'admin')
    ON CONFLICT (user_id, role) DO NOTHING;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

-- momentos (fotos/vídeos dos clientes, moderados pelo admin)
CREATE TABLE IF NOT EXISTS public.momentos (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL,
  media_url TEXT NOT NULL,
  media_type TEXT NOT NULL,
  caption TEXT,
  status TEXT NOT NULL DEFAULT 'pendente',
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
ALTER TABLE public.momentos ADD COLUMN IF NOT EXISTS caption TEXT;
ALTER TABLE public.momentos ADD COLUMN IF NOT EXISTS status TEXT NOT NULL DEFAULT 'pendente';
ALTER TABLE public.momentos ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ NOT NULL DEFAULT now();
ALTER TABLE public.momentos ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Anyone can view approved momentos" ON public.momentos;
CREATE POLICY "Anyone can view approved momentos" ON public.momentos
  FOR SELECT USING (status = 'aprovado' OR auth.uid() = user_id OR public.has_role(auth.uid(), 'admin'));
DROP POLICY IF EXISTS "Users insert own momentos" ON public.momentos;
CREATE POLICY "Users insert own momentos" ON public.momentos
  FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id AND status = 'pendente');
DROP POLICY IF EXISTS "Admins manage momentos" ON public.momentos;
CREATE POLICY "Admins manage momentos" ON public.momentos
  FOR ALL TO authenticated USING (public.has_role(auth.uid(), 'admin')) WITH CHECK (public.has_role(auth.uid(), 'admin'));

-- concierge_dates (datas especiais dos clientes)
CREATE TABLE IF NOT EXISTS public.concierge_dates (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL,
  date DATE NOT NULL,
  event_type TEXT NOT NULL,
  notes TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
ALTER TABLE public.concierge_dates ADD COLUMN IF NOT EXISTS notes TEXT;
ALTER TABLE public.concierge_dates ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ NOT NULL DEFAULT now();
ALTER TABLE public.concierge_dates ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Users manage own concierge dates" ON public.concierge_dates;
CREATE POLICY "Users manage own concierge dates" ON public.concierge_dates
  FOR ALL TO authenticated USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);
DROP POLICY IF EXISTS "Admins view concierge dates" ON public.concierge_dates;
CREATE POLICY "Admins view concierge dates" ON public.concierge_dates
  FOR SELECT TO authenticated USING (public.has_role(auth.uid(), 'admin'));

-- subscriptions (plano escolhido em /assinaturas; upsert por user_id)
CREATE TABLE IF NOT EXISTS public.subscriptions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL UNIQUE,
  plan_id TEXT NOT NULL,
  plan_name TEXT NOT NULL,
  price NUMERIC NOT NULL DEFAULT 0,
  status TEXT NOT NULL DEFAULT 'pending',
  has_min_term BOOLEAN NOT NULL DEFAULT false,
  min_term_months INTEGER NOT NULL DEFAULT 0,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
ALTER TABLE public.subscriptions ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Users manage own subscription" ON public.subscriptions;
CREATE POLICY "Users manage own subscription" ON public.subscriptions
  FOR ALL TO authenticated USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);
DROP POLICY IF EXISTS "Admins manage subscriptions" ON public.subscriptions;
CREATE POLICY "Admins manage subscriptions" ON public.subscriptions
  FOR ALL TO authenticated USING (public.has_role(auth.uid(), 'admin')) WITH CHECK (public.has_role(auth.uid(), 'admin'));
-- a tabela pode já existir em produção com formato antigo
ALTER TABLE public.subscriptions ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ NOT NULL DEFAULT now();
ALTER TABLE public.subscriptions ADD COLUMN IF NOT EXISTS has_min_term BOOLEAN NOT NULL DEFAULT false;
ALTER TABLE public.subscriptions ADD COLUMN IF NOT EXISTS min_term_months INTEGER NOT NULL DEFAULT 0;
DROP TRIGGER IF EXISTS update_subscriptions_updated_at ON public.subscriptions;
CREATE TRIGGER update_subscriptions_updated_at BEFORE UPDATE ON public.subscriptions
  FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();

-- cart_items (o painel admin conta carrinhos abandonados)
CREATE TABLE IF NOT EXISTS public.cart_items (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL,
  product_id UUID,
  quantity INTEGER NOT NULL DEFAULT 1,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
ALTER TABLE public.cart_items ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ NOT NULL DEFAULT now();
ALTER TABLE public.cart_items ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Users manage own cart" ON public.cart_items;
CREATE POLICY "Users manage own cart" ON public.cart_items
  FOR ALL TO authenticated USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);
DROP POLICY IF EXISTS "Admins view carts" ON public.cart_items;
CREATE POLICY "Admins view carts" ON public.cart_items
  FOR SELECT TO authenticated USING (public.has_role(auth.uid(), 'admin'));

-- Chaves estrangeiras para profiles: sem elas o PostgREST não consegue fazer
-- os joins "profiles ( ... )" usados nos painéis admin.
DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['momentos','concierge_dates','user_subscriptions'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = t || '_user_id_profiles_fkey') THEN
      EXECUTE format(
        'ALTER TABLE public.%I ADD CONSTRAINT %I FOREIGN KEY (user_id) REFERENCES public.profiles(user_id) ON DELETE CASCADE NOT VALID',
        t, t || '_user_id_profiles_fkey');
    END IF;
  END LOOP;
END $$;

-- Recarrega o cache de schema da API
NOTIFY pgrst, 'reload schema';

COMMIT;
