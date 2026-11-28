-- 006: Fix role mismatch. Migration 002 policies reference 'officer' but the user_role enum never defined it,
-- so every officer-only policy silently failed. Also add 'agro_dealer' (service providers).
-- Kept separate from 007: a new enum value cannot be used in the same transaction that adds it.
-- New roles are NOT self-serve: 002's signup trigger only auto-approves buyer/farmer/fpo/bulk/rider,
-- so officer and agro_dealer accounts need admin approval.
alter type user_role add value if not exists 'officer';
alter type user_role add value if not exists 'agro_dealer';
