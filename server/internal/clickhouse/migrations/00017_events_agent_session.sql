-- +goose NO TRANSACTION
-- +goose Up
-- An AI session or the AI sessions of a host that go over a limit of the agent rule.
ALTER TABLE {{.DB}}.events MODIFY COLUMN kind Enum8('threshold_crossed' = 1, 'reachability_changed' = 2, 'sampler_version' = 3, 'long_process' = 4, 'registered' = 5, 'agent_session' = 6);

-- +goose Down
-- The new value cannot stay in the enum when a row uses it, so delete these rows first.
ALTER TABLE {{.DB}}.events DELETE WHERE kind = 'agent_session' SETTINGS mutations_sync = 2;
ALTER TABLE {{.DB}}.events MODIFY COLUMN kind Enum8('threshold_crossed' = 1, 'reachability_changed' = 2, 'sampler_version' = 3, 'long_process' = 4, 'registered' = 5);
