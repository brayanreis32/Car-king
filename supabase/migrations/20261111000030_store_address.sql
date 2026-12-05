-- =============================================================================
-- CARKING — 30 · Endereço da loja
-- =============================================================================
-- * Grava o endereço da loja nas Configurações da empresa (sai no contrato).
--   Pode ser mudado depois em Configurações.
-- =============================================================================

update public.companies
   set address = '410 Norfolk St', city = 'Holliston', state = 'MA', zip = '01746'
 where name ilike 'Car King%';
