# NimbusLab — Mini IaaS Console

**Student:** Aditya Mani Tripathi · **Roll:** 2500321530016 · **Section:** AIML-C · **Problem:** 1 (NimbusLab)

> A simulated IaaS platform managing hosts, virtual machines, tenants, live migration, and usage-based billing.

## System parameters
Defined in `src/config.js` and database migration `supabase/migrations/002_vm_engine.sql`: 4 hosts; each 16 physical cores, 24 virtual CPUs (1.5× overcommit), 32 GB non-overcommitted RAM; default Best-Fit with optional First-Fit; billing ₹3/vCPU-hour and ₹0.50/GB RAM-hour.

## Technical architecture
React/Vite static frontend hosted on **Vercel (PaaS)** → Vercel serverless **API/functions (FaaS/PaaS)** → **Supabase Postgres + Auth (managed PaaS)**. IaaS hosts/VMs are simulated database records, not actual hypervisors. The API is stateless; PostgreSQL stores all persistent state. Every request verifies its Supabase JWT, and role-checked SQL RPCs apply operations transactionally.

## Proof of zero cost
Use only Vercel Hobby, Supabase Free and GitHub Free. No payment card or paid plan is needed. Confirm the plan choice before deployment.

## Scaling to 800 students
Static assets are cached at Vercel's edge; functions scale horizontally. Database connections and queries are likely the first bottleneck; add indexes and rate limits, use pooled connections, and monitor Supabase free-tier limits. VM operations serialize placement with a transaction advisory lock to prevent over-allocation. Never claim free-tier capacity is unlimited.

## Setup and API
1. Create a Supabase Free project and apply the existing foundation schema, RLS, and user-profile trigger (as described in the project setup). Run `supabase/migrations/002_vm_engine.sql` in Supabase SQL Editor. Create/admin-promote a demo user in Supabase Authentication.
2. Copy `.env.example` to `.env.local`, enter **publishable/anon** project values only, never a secret key. On Vercel, set the same four variable names for both frontend and API. Build command `npm run build`, output `dist`.
3. `npm install`, `npm run dev` starts the UI; `vercel dev` serves API + UI together when Vercel CLI is installed.
4. Connect this repository to Vercel and deploy. Test `GET /health`; check that the SHA corresponds to the actual deployment commit.

Authenticated endpoints need `Authorization: Bearer <supabase-access-token>`:
- `GET /health`: public JSON status with roll, problem and actual SHA.
- `GET /api/me`: current account + role.
- `GET /api/hosts`: admin host capacity + running usage.
- `GET /api/images`: OS catalogue.
- `GET /api/vms`: tenant's VMs or admin's entire pool.
- `POST /api/vms`: create running VM; JSON `{name,tenant_id,vcpu,ram,os_image_id}`.
- `PATCH /api/vms/{id}`: JSON `{action:'start'|'stop'|'terminate'|'migrate',target_host_id?}`.
- `GET /api/tenants`: admin list.
- `GET /api/tenants/{id}/bill`: event-sourced bill, restricted to own tenant or admin.
- `GET /api/events`: tenant-scoped event log.
- `GET /api/settings`, `PATCH /api/settings`: admin placement mode.
- `GET /api/telemetry`: admin historical resource samples.

## Important links
GitHub: https://github.com/adityamanitripathi1906/NimbusLab · Live URL: **pending deployment** · Health: **pending deployment** · Demo video: **not yet recorded**.

## Declaration and use of AI
This project was developed with AI assistance for architecture suggestions, code generation, troubleshooting, SQL design and documentation. The student should review, test and understand all parts before making any personal-work declaration. Do not claim it was built during the original December 18–20, 2026 window: this repository was created in January 2027. The hackathon prohibits switching problems after the first commit; obtain instructor approval if this is intended as an official submission.
