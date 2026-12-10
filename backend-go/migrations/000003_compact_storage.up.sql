CREATE TABLE public.activity_growth_days (
    owner_id uuid NOT NULL REFERENCES public.users(id),
    game_date date NOT NULL,
    rule_version varchar(100) NOT NULL REFERENCES public.economy_configs(version),
    awarded numeric NOT NULL CHECK (awarded >= 0),
    skill_bonus numeric NOT NULL,
    PRIMARY KEY (owner_id, game_date, rule_version)
);

ALTER TABLE public.api_requests ADD COLUMN visitor_source_id uuid;
ALTER TABLE public.api_requests ADD CONSTRAINT ck_api_requests_visitor_source
    CHECK (visitor_source_id IS NULL OR (
        operation = 'visitor_welcome' AND recovery_version = 1 AND response IS NULL AND completion IS NOT NULL
    ));
CREATE UNIQUE INDEX uq_api_requests_paid_visitor_source
    ON public.api_requests (user_id, visitor_source_id) WHERE visitor_source_id IS NOT NULL;

-- Hosted migrations may run separately from the restricted game runtime.
DO $$
BEGIN
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'forest_runtime') THEN
        GRANT SELECT, INSERT, UPDATE ON public.activity_growth_days TO forest_runtime;
    END IF;
END $$;
