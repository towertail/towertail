// Package boltjson keeps JSON values in the buckets of a Bolt file.
package boltjson

import (
	"bytes"
	"encoding/json"

	bolt "go.etcd.io/bbolt"
)

// Bucket is a Bolt bucket with a JSON T for each key.
type Bucket[T any] struct {
	Name string
	// Missing is the error for a key with no value.
	Missing error
}

// Create makes the buckets that are not there.
func Create(db *bolt.DB, names ...string) error {
	return db.Update(func(tx *bolt.Tx) error {
		for _, name := range names {
			if _, err := tx.CreateBucketIfNotExists([]byte(name)); err != nil {
				return err
			}
		}
		return nil
	})
}

// In gives the Bolt bucket in the transaction.
func (b Bucket[T]) In(tx *bolt.Tx) *bolt.Bucket { return tx.Bucket([]byte(b.Name)) }

// Get gives the value of the key, or the error Missing.
func (b Bucket[T]) Get(tx *bolt.Tx, key []byte) (T, error) {
	var v T
	data := b.In(tx).Get(key)
	if data == nil {
		return v, b.Missing
	}
	err := json.Unmarshal(data, &v)
	return v, err
}

func (b Bucket[T]) Put(tx *bolt.Tx, key []byte, v T) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return b.In(tx).Put(key, data)
}

// All gives the values of the keys with the prefix, in key order.
func (b Bucket[T]) All(tx *bolt.Tx, prefix []byte) ([]T, error) {
	var out []T
	c := b.In(tx).Cursor()
	for k, data := c.Seek(prefix); k != nil && bytes.HasPrefix(k, prefix); k, data = c.Next() {
		var v T
		if err := json.Unmarshal(data, &v); err != nil {
			return out, err
		}
		out = append(out, v)
	}
	return out, nil
}

// Load is Get in its own transaction.
func (b Bucket[T]) Load(db *bolt.DB, key []byte) (T, error) {
	var v T
	err := db.View(func(tx *bolt.Tx) error {
		var err error
		v, err = b.Get(tx, key)
		return err
	})
	return v, err
}

// Save is Put in its own transaction.
func (b Bucket[T]) Save(db *bolt.DB, key []byte, v T) error {
	return db.Update(func(tx *bolt.Tx) error { return b.Put(tx, key, v) })
}

// List is All in its own transaction.
func (b Bucket[T]) List(db *bolt.DB, prefix []byte) ([]T, error) {
	var out []T
	err := db.View(func(tx *bolt.Tx) error {
		var err error
		out, err = b.All(tx, prefix)
		return err
	})
	return out, err
}

// Edit runs fn on the value of the key in one transaction and keeps the
// result. If fn gives an error, the stored value does not change.
func (b Bucket[T]) Edit(db *bolt.DB, key []byte, fn func(*T) error) (T, error) {
	var v T
	err := db.Update(func(tx *bolt.Tx) error {
		var err error
		if v, err = b.Get(tx, key); err != nil {
			return err
		}
		if err := fn(&v); err != nil {
			return err
		}
		return b.Put(tx, key, v)
	})
	return v, err
}
