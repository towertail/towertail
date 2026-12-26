package store

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"time"

	"github.com/google/uuid"
	bolt "go.etcd.io/bbolt"

	"github.com/towertail/towertail/server/internal/boltjson"
)

// BoltStore is the self-hosted ConfigStore. State lives in a single
// BoltDB file so operators don't have to stand up a separate database
// for the v1 deployment.
type BoltStore struct {
	db *bolt.DB
}

var (
	bucketNodes    = boltjson.Bucket[Node]{Name: "nodes", Missing: ErrNotFound}
	bucketSettings = boltjson.Bucket[ServerSettings]{Name: "settings", Missing: ErrNotFound}
	bucketTokens   = boltjson.Bucket[Token]{Name: "tokens", Missing: ErrNotFound}
	bucketUsers    = boltjson.Bucket[boltUser]{Name: "users", Missing: ErrNotFound}
	bucketControl  = boltjson.Bucket[ControlMessage]{Name: "control", Missing: ErrNotFound}
	bucketChannels = boltjson.Bucket[Channel]{Name: "channels", Missing: ErrNotFound}
	// bucketRulesBackups: key = orgID | backup id.
	bucketRulesBackups = boltjson.Bucket[RulesBackup]{Name: "rules_backups", Missing: ErrNotFound}
)

// OpenBolt initialises the ConfigStore backed by a BoltDB file at the
// given directory. The file is named config.db. Creates the directory
// when absent.
func OpenBolt(dir string) (*BoltStore, error) {
	db, err := OpenBoltFile(dir, "config.db")
	if err != nil {
		return nil, err
	}
	s := &BoltStore{db: db}
	if err := s.init(); err != nil {
		_ = db.Close()
		return nil, err
	}
	return s, nil
}

// OpenBoltFile opens the BoltDB file name in dir. Creates the directory
// when absent.
func OpenBoltFile(dir, name string) (*bolt.DB, error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, fmt.Errorf("mkdir %s: %w", dir, err)
	}
	path := filepath.Join(dir, name)
	db, err := bolt.Open(path, 0o600, &bolt.Options{Timeout: 3 * time.Second})
	if err != nil {
		return nil, fmt.Errorf("open %s: %w", path, err)
	}
	return db, nil
}

func (s *BoltStore) init() error {
	return boltjson.Create(s.db, bucketNodes.Name, bucketSettings.Name, bucketTokens.Name, bucketUsers.Name,
		bucketControl.Name, bucketChannels.Name, bucketRulesBackups.Name)
}

func (s *BoltStore) Close() error { return s.db.Close() }

// DB gives the Bolt database to stores that keep their own buckets in
// the same file.
func (s *BoltStore) DB() *bolt.DB { return s.db }

// nodes bucket layout: key = orgID-bytes | nodeID-bytes, value = JSON.
// The channels bucket uses the same key.
func nodeKey(orgID, nodeID uuid.UUID) []byte {
	k := make([]byte, 32)
	copy(k, orgID[:])
	copy(k[16:], nodeID[:])
	return k
}

func (s *BoltStore) ListNodes(_ context.Context, orgID uuid.UUID) ([]Node, error) {
	return bucketNodes.List(s.db, orgID[:])
}

func (s *BoltStore) GetNode(_ context.Context, orgID, id uuid.UUID) (Node, error) {
	return bucketNodes.Load(s.db, nodeKey(orgID, id))
}

func (s *BoltStore) PutNode(_ context.Context, orgID uuid.UUID, node Node) error {
	if node.ID == uuid.Nil {
		return errors.New("store: node id required")
	}
	return s.db.Update(func(tx *bolt.Tx) error {
		key := nodeKey(orgID, node.ID)
		old, err := bucketNodes.Get(tx, key)
		switch {
		case errors.Is(err, ErrNotFound):
			node.CreatedAt = time.Now().UTC()
		case err != nil:
			return err
		default:
			node.CreatedAt = old.CreatedAt
		}
		return bucketNodes.Put(tx, key, node)
	})
}

func (s *BoltStore) EditNode(_ context.Context, orgID, id uuid.UUID, f func(*Node) error) (Node, error) {
	return bucketNodes.Edit(s.db, nodeKey(orgID, id), func(n *Node) error {
		created := n.CreatedAt
		if err := f(n); err != nil {
			return err
		}
		n.ID, n.CreatedAt = id, created
		return nil
	})
}

// FindNodeByMachineID gives the node of the org with the machine id.
func (s *BoltStore) FindNodeByMachineID(ctx context.Context, orgID uuid.UUID, machineID string) (Node, error) {
	if machineID == "" {
		return Node{}, ErrNotFound
	}
	nodes, err := s.ListNodes(ctx, orgID)
	if err != nil {
		return Node{}, err
	}
	for _, n := range nodes {
		if n.MachineID == machineID {
			return n, nil
		}
	}
	return Node{}, ErrNotFound
}

func (s *BoltStore) DeleteNode(_ context.Context, orgID, id uuid.UUID) error {
	return s.db.Update(func(tx *bolt.Tx) error {
		return bucketNodes.In(tx).Delete(nodeKey(orgID, id))
	})
}

func (s *BoltStore) GetSettings(_ context.Context, orgID uuid.UUID) (ServerSettings, error) {
	return orDefault(bucketSettings.Load(s.db, orgID[:]))
}

// orDefault gives the default settings when the org has none.
func orDefault(v ServerSettings, err error) (ServerSettings, error) {
	if errors.Is(err, ErrNotFound) {
		return DefaultServerSettings(), nil
	}
	return v, err
}

func (s *BoltStore) PutSettings(_ context.Context, orgID uuid.UUID, settings ServerSettings) error {
	return bucketSettings.Save(s.db, orgID[:], settings)
}

func (s *BoltStore) EditSettings(_ context.Context, orgID uuid.UUID, f func(*ServerSettings) error) (ServerSettings, error) {
	var out ServerSettings
	err := s.db.Update(func(tx *bolt.Tx) error {
		var err error
		if out, err = orDefault(bucketSettings.Get(tx, orgID[:])); err != nil {
			return err
		}
		if err := f(&out); err != nil {
			return err
		}
		return bucketSettings.Put(tx, orgID[:], out)
	})
	return out, err
}

// token bucket layout:
//
//	hash-bytes → JSON token (primary index used by auth middleware)
//
// plus a parallel bucket "tokens_index" keyed by token UUID? Kept simple
// for v1 — ListTokens scans all entries.
func (s *BoltStore) PutToken(_ context.Context, t Token) error {
	if len(t.Hash) == 0 {
		return errors.New("store: token hash required")
	}
	return bucketTokens.Save(s.db, t.Hash, t)
}

func (s *BoltStore) GetTokenByHash(_ context.Context, hash []byte) (Token, error) {
	return bucketTokens.Load(s.db, hash)
}

func (s *BoltStore) DeleteToken(_ context.Context, id uuid.UUID) error {
	return s.db.Update(func(tx *bolt.Tx) error {
		b := bucketTokens.In(tx)
		c := b.Cursor()
		for k, v := c.First(); k != nil; k, v = c.Next() {
			var t Token
			if err := json.Unmarshal(v, &t); err != nil {
				continue
			}
			if t.ID == id {
				return b.Delete(k)
			}
		}
		return ErrNotFound
	})
}

func (s *BoltStore) ListTokens(_ context.Context, orgID uuid.UUID) ([]Token, error) {
	all, err := bucketTokens.List(s.db, nil)
	return slices.DeleteFunc(all, func(t Token) bool { return t.OrgID != orgID }), err
}

func (s *BoltStore) TouchToken(_ context.Context, hash []byte, at time.Time) error {
	_, err := bucketTokens.Edit(s.db, hash, func(t *Token) error {
		t.LastUsedAt = &at
		return nil
	})
	if errors.Is(err, ErrNotFound) {
		return nil
	}
	return err
}

// boltUser keeps the password hash, which the JSON of User leaves out.
type boltUser struct {
	User
	PasswordHash string `json:"passwordHash,omitempty"`
}

func (s *BoltStore) PutUser(_ context.Context, u User) error {
	if u.ID == uuid.Nil {
		u.ID = uuid.New()
	}
	if u.CreatedAt.IsZero() {
		u.CreatedAt = time.Now().UTC()
	}
	return bucketUsers.Save(s.db, []byte(u.Email), boltUser{User: u, PasswordHash: u.PasswordHash})
}

func (s *BoltStore) GetUserByEmail(_ context.Context, email string) (User, error) {
	u, err := bucketUsers.Load(s.db, []byte(email))
	u.User.PasswordHash = u.PasswordHash
	return u.User, err
}

// channels bucket layout: key = orgID | channelID, value = JSON.
func (s *BoltStore) ListChannels(_ context.Context, orgID uuid.UUID) ([]Channel, error) {
	return bucketChannels.List(s.db, orgID[:])
}

func (s *BoltStore) GetChannel(_ context.Context, orgID, id uuid.UUID) (Channel, error) {
	return bucketChannels.Load(s.db, nodeKey(orgID, id))
}

func (s *BoltStore) PutChannel(_ context.Context, ch Channel) error {
	if ch.ID == uuid.Nil {
		return errors.New("store: channel id required")
	}
	return bucketChannels.Save(s.db, nodeKey(ch.OrgID, ch.ID), ch)
}

func (s *BoltStore) DeleteChannel(_ context.Context, orgID, id uuid.UUID) error {
	return s.db.Update(func(tx *bolt.Tx) error {
		b := bucketChannels.In(tx)
		k := nodeKey(orgID, id)
		if b.Get(k) == nil {
			return ErrNotFound
		}
		return b.Delete(k)
	})
}

// control bucket layout: key = nodeID | createdAt-nanos | msgID, value = JSON.
func controlKey(msg ControlMessage) []byte {
	k := make([]byte, 16+8+16)
	copy(k, msg.NodeID[:])
	nanos := msg.CreatedAt.UnixNano()
	for i := 0; i < 8; i++ {
		k[16+i] = byte(nanos >> (56 - 8*i))
	}
	copy(k[24:], msg.ID[:])
	return k
}

func (s *BoltStore) EnqueueControl(_ context.Context, msg ControlMessage) error {
	if msg.ID == uuid.Nil {
		msg.ID = uuid.New()
	}
	if msg.CreatedAt.IsZero() {
		msg.CreatedAt = time.Now().UTC()
	}
	return bucketControl.Save(s.db, controlKey(msg), msg)
}

func (s *BoltStore) ClaimControl(_ context.Context, nodeID uuid.UUID) (ControlMessage, error) {
	var out ControlMessage
	err := s.db.Update(func(tx *bolt.Tx) error {
		b := bucketControl.In(tx)
		c := b.Cursor()
		prefix := nodeID[:]
		k, v := c.Seek(prefix)
		if k == nil || !bytes.HasPrefix(k, prefix) {
			return ErrNotFound
		}
		if err := json.Unmarshal(v, &out); err != nil {
			return err
		}
		return b.Delete(k)
	})
	return out, err
}
