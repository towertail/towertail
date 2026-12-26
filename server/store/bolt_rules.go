package store

import (
	"context"
	"slices"
	"time"

	"github.com/google/uuid"
	bolt "go.etcd.io/bbolt"
)

func (s *BoltStore) ReplaceRules(_ context.Context, orgID uuid.UUID, ch RulesChange) (RulesBackup, error) {
	if err := ch.Validate(); err != nil {
		return RulesBackup{}, err
	}
	hosts := make([]uuid.UUID, 0, len(ch.Hosts))
	for id := range ch.Hosts {
		hosts = append(hosts, id)
	}
	var out RulesBackup
	err := s.db.Update(func(tx *bolt.Tx) error {
		settings, nodes, err := s.loadRuleTargets(tx, orgID, ch.Org != nil, hosts)
		if err != nil {
			return err
		}
		out = ch.apply(settings, nodes)
		return s.saveRuleTargets(tx, orgID, settings, nodes, out)
	})
	return out, err
}

func (s *BoltStore) EditRules(_ context.Context, orgID uuid.UUID, ed RulesEdit) (RulesBackup, error) {
	var out RulesBackup
	err := s.db.Update(func(tx *bolt.Tx) error {
		settings, nodes, err := s.loadRuleTargets(tx, orgID, ed.Org, ed.Hosts)
		if err != nil {
			return err
		}
		if out, err = ed.run(settings, nodes); err != nil {
			return err
		}
		return s.saveRuleTargets(tx, orgID, settings, nodes, out)
	})
	if err != nil {
		return RulesBackup{}, err
	}
	return out, nil
}

// loadRuleTargets reads the settings (when org is set) and the nodes. A
// missing node gives ErrNotFound.
func (s *BoltStore) loadRuleTargets(tx *bolt.Tx, orgID uuid.UUID, org bool, hosts []uuid.UUID) (*ServerSettings, map[uuid.UUID]*Node, error) {
	var settings *ServerSettings
	if org {
		v, err := orDefault(bucketSettings.Get(tx, orgID[:]))
		if err != nil {
			return nil, nil, err
		}
		settings = &v
	}
	nodes := make(map[uuid.UUID]*Node, len(hosts))
	for _, id := range hosts {
		n, err := bucketNodes.Get(tx, nodeKey(orgID, id))
		if err != nil {
			return nil, nil, err
		}
		nodes[id] = &n
	}
	return settings, nodes, nil
}

// saveRuleTargets writes the targets. A backup with an id is written too,
// and the backups older than the TTL are deleted.
func (s *BoltStore) saveRuleTargets(tx *bolt.Tx, orgID uuid.UUID, settings *ServerSettings, nodes map[uuid.UUID]*Node, out RulesBackup) error {
	if settings != nil {
		if err := bucketSettings.Put(tx, orgID[:], *settings); err != nil {
			return err
		}
	}
	for id, n := range nodes {
		if err := bucketNodes.Put(tx, nodeKey(orgID, id), *n); err != nil {
			return err
		}
	}
	if out.ID == uuid.Nil {
		return nil
	}
	if err := bucketRulesBackups.Put(tx, nodeKey(orgID, out.ID), out); err != nil {
		return err
	}
	all, err := bucketRulesBackups.All(tx, orgID[:])
	if err != nil {
		return err
	}
	cutoff := out.At.Add(-RulesBackupTTL)
	for _, rb := range all {
		if rb.At.Before(cutoff) {
			if err := bucketRulesBackups.In(tx).Delete(nodeKey(orgID, rb.ID)); err != nil {
				return err
			}
		}
	}
	return nil
}

func (s *BoltStore) ListRulesBackups(_ context.Context, orgID uuid.UUID) ([]RulesBackup, error) {
	cutoff := time.Now().Add(-RulesBackupTTL)
	all, err := bucketRulesBackups.List(s.db, orgID[:])
	out := slices.DeleteFunc(all, func(rb RulesBackup) bool { return !rb.At.After(cutoff) })
	slices.SortFunc(out, func(a, b RulesBackup) int { return b.At.Compare(a.At) })
	return out, err
}

func (s *BoltStore) GetRulesBackup(_ context.Context, orgID, id uuid.UUID) (RulesBackup, error) {
	rb, err := bucketRulesBackups.Load(s.db, nodeKey(orgID, id))
	if err == nil && !rb.At.After(time.Now().Add(-RulesBackupTTL)) {
		return RulesBackup{}, ErrNotFound
	}
	return rb, err
}
