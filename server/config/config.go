package config

import (
	"errors"
	"fmt"
	"log/slog"
	"net/url"
	"os"
	"path/filepath"
	"runtime/debug"
	"slices"
	"strings"
	"time"

	"github.com/knadh/koanf/parsers/yaml"
	"github.com/knadh/koanf/providers/env"
	"github.com/knadh/koanf/providers/file"
	"github.com/knadh/koanf/v2"
)

// Config is the fully resolved server configuration. Values are loaded
// from (in order, last wins): defaults → YAML file at TT_CONFIG_FILE →
// environment variables with the TT_ prefix.
type Config struct {
	HTTP       HTTPConfig
	ClickHouse ClickHouseConfig
	Postgres   PostgresConfig
	Auth       AuthConfig
	Storage    StorageConfig
	Ingest     IngestConfig
	Log        LogConfig
	Cloud      CloudConfig
	Notify     NotifyConfig
	Sampler    SamplerConfig
	Stream     StreamConfig
	MCP        MCPConfig
	Cleanup    CleanupConfig
	// Assistant comes from the env var TT_ASSISTANT (one JSON object), so
	// koanf does not decode it.
	Assistant AssistantConfig `koanf:"-"`
}

// MCPConfig is for the MCP server at /mcp.
type MCPConfig struct {
	// Enabled turns on the read-only MCP server. The default is true.
	Enabled bool `koanf:"enabled"`
	// ResourceURL is the public URL of /mcp, for example
	// https://api.towertail.com/mcp. /mcp/v1 is ResourceURL + "/v1".
	ResourceURL string `koanf:"resource_url"`
	// AuthorizationServer is the issuer URL of the OAuth server. OAuth is
	// on when this and ResourceURL are both set.
	AuthorizationServer string `koanf:"authorization_server"`
	// DocsURL is the documentation page that the resource metadata names.
	DocsURL string `koanf:"docs_url"`
	// AppURL is the base URL of the dashboard. The MCP tools search and
	// fetch use it for the url of a result. Empty means no url.
	AppURL string `koanf:"app_url"`
}

// CleanupConfig is the WebAuthn relying party of the signed cleanup
// orders. An empty RPID turns off the passkey routes.
type CleanupConfig struct {
	// RPID is the WebAuthn RP ID, for example towertail.com.
	RPID string `koanf:"rp_id"`
	// Origins are the web origins that can sign. Empty gives https://<rp_id>.
	Origins []string `koanf:"origins"`
}

// normalize sets the default origin and checks that each origin is on the
// RP ID or below it.
func (c *CleanupConfig) normalize() error {
	c.RPID = strings.ToLower(strings.TrimSpace(c.RPID))
	if c.RPID == "" {
		c.Origins = nil
		return nil
	}
	if strings.ContainsAny(c.RPID, ":/ ") {
		return fmt.Errorf("cleanup.rp_id %q must be a host name", c.RPID)
	}
	// An env var gives one text with commas.
	var origins []string
	for _, o := range c.Origins {
		for _, part := range strings.Split(o, ",") {
			if part = strings.TrimSpace(part); part != "" {
				origins = append(origins, part)
			}
		}
	}
	c.Origins = origins
	if len(c.Origins) == 0 {
		c.Origins = []string{"https://" + c.RPID}
	}
	for i, o := range c.Origins {
		o = strings.TrimRight(o, "/")
		u, err := url.Parse(o)
		local := u != nil && u.Scheme == "http" && u.Hostname() == "localhost"
		if err != nil || (u.Scheme != "https" && !local) || u.Path != "" || u.Host == "" {
			return fmt.Errorf("cleanup.origins: %q must be an https origin", o)
		}
		if h := u.Hostname(); h != c.RPID && !strings.HasSuffix(h, "."+c.RPID) {
			return fmt.Errorf("cleanup.origins: %q is not on the RP ID %s", o, c.RPID)
		}
		c.Origins[i] = o
	}
	return nil
}

// OAuth tells if the MCP server accepts OAuth tokens.
func (c MCPConfig) OAuth() bool {
	return c.ResourceURL != "" && c.AuthorizationServer != ""
}

// Resources gives the audiences that an OAuth token can have: the URL of
// each MCP path.
func (c MCPConfig) Resources() []string {
	return []string{c.ResourceURL, c.ResourceURL + "/v1"}
}

func (c MCPConfig) validate() error {
	if (c.ResourceURL == "") != (c.AuthorizationServer == "") {
		return errors.New("mcp.resource_url and mcp.authorization_server must be set together")
	}
	for name, v := range map[string]string{"mcp.resource_url": c.ResourceURL, "mcp.authorization_server": c.AuthorizationServer} {
		if v == "" {
			continue
		}
		if u, err := url.Parse(v); err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
			return fmt.Errorf("%s %q must be an http or https URL", name, v)
		}
	}
	return nil
}

// StreamConfig is for the /v1/stream websocket.
type StreamConfig struct {
	// LegacySamples sends the full sample frames to clients that do not
	// ask for a lease (?lease=1). When false, they get events only.
	LegacySamples bool `koanf:"legacy_samples"`
	// LiveInterval is the push interval of a host that a view lease
	// covers. Load refuses a value under 1 s.
	LiveInterval time.Duration `koanf:"live_interval"`
	// IdleInterval is the push interval of a host with no lease. Load
	// refuses a value under LiveInterval.
	IdleInterval time.Duration `koanf:"idle_interval"`
	// MaxLeasesPerUser is the most active view leases of one user. 0
	// means no limit. Load refuses a negative value.
	MaxLeasesPerUser int `koanf:"max_leases_per_user"`
	// Compression is the permessage-deflate mode of the stream: "off" or
	// "no_context_takeover". Load refuses other values.
	Compression string `koanf:"compression"`
}

// SamplerConfig is for the samplers that push to this server.
type SamplerConfig struct {
	// LatestVersion is the sampler version that the server asks older
	// samplers to run, for example "0.7.1". Empty means the sampler module
	// version of this build. "off" means no order.
	LatestVersion string `koanf:"latest_version"`
}

// samplerModule gives the version of the sampler module in this build.
var samplerModule = func() string {
	info, ok := debug.ReadBuildInfo()
	if !ok {
		return ""
	}
	for _, d := range info.Deps {
		if d.Path == "github.com/towertail/sampler" {
			if d.Replace != nil {
				return ""
			}
			return strings.TrimPrefix(d.Version, "v")
		}
	}
	return ""
}

// Latest gives the version of the update order, or "" for no order.
func (c SamplerConfig) Latest() string {
	switch v := strings.TrimSpace(c.LatestVersion); v {
	case "off":
		return ""
	case "":
		return samplerModule()
	default:
		return v
	}
}

type HTTPConfig struct {
	Addr            string        `koanf:"addr"`
	ReadTimeout     time.Duration `koanf:"read_timeout"`
	WriteTimeout    time.Duration `koanf:"write_timeout"`
	ShutdownTimeout time.Duration `koanf:"shutdown_timeout"`
	// CORSAllowOrigins defaults to ["*"]. Tighten in production when the
	// Mac app never calls you — this is a defense-in-depth knob only,
	// since bearer tokens are required on every route anyway.
	CORSAllowOrigins []string `koanf:"cors_allow_origins"`
	// CORSAllowCredentials lets the browser send cookies from the allowed
	// origins. Load refuses it with the origin "*".
	CORSAllowCredentials bool `koanf:"cors_allow_credentials"`
	// RateLimitRPS is requests-per-second per-IP on the generic limiter
	// (everything except /v1/ingest, which has its own budget).
	RateLimitRPS int `koanf:"rate_limit_rps"`
	// IngestRateLimitRPS allows samplers pushing metrics to exceed the
	// generic rate limit — a busy fleet can easily push > 10 rps/host.
	IngestRateLimitRPS int `koanf:"ingest_rate_limit_rps"`
	// APIKeyRateLimitRPS and APIKeyRateLimitBurst are the budget of each
	// API key, on top of the limit of each IP.
	APIKeyRateLimitRPS   float64 `koanf:"api_key_rate_limit_rps"`
	APIKeyRateLimitBurst int     `koanf:"api_key_rate_limit_burst"`
	// TrustedProxyHeader is the header with the client IP, for the rate
	// limits and the logs. Empty means the socket address. Use
	// "X-Forwarded-For" behind a proxy on a private address (Caddy), or
	// "CF-Connecting-IP" behind a Cloudflare Tunnel. Set it only when no
	// client can reach the server past the proxy.
	TrustedProxyHeader string `koanf:"trusted_proxy_header"`
	// PublicURL is the address that samplers use to reach the server. It
	// goes into the enroll reply. Empty means the host of the request.
	PublicURL string `koanf:"public_url"`
}

type ClickHouseConfig struct {
	// Disabled skips ClickHouse entirely: no client, no migrations, no batcher.
	// Ingest, history, and readyz respond as if CH is absent; the WS hub still
	// fans incoming samples to subscribers. Intended for local dev boxes
	// without Docker (`TT_CLICKHOUSE__DISABLED=true`) where you want the real
	// server + real sampler code path minus persistence. Not for production.
	Disabled bool   `koanf:"disabled"`
	Addr     string `koanf:"addr"`
	// Addrs, if set, replaces Addr with a list of servers.
	Addrs []string `koanf:"addrs"`
	// Secure dials with TLS.
	Secure           bool          `koanf:"secure"`
	Database         string        `koanf:"database"`
	User             string        `koanf:"user"`
	Password         string        `koanf:"password"`
	PasswordFile     string        `koanf:"password_file"`
	DialTimeout      time.Duration `koanf:"dial_timeout"`
	MaxOpenConns     int           `koanf:"max_open_conns"`
	MaxIdleConns     int           `koanf:"max_idle_conns"`
	ConnMaxLifetime  time.Duration `koanf:"conn_max_lifetime"`
	BatchFlushRows   int           `koanf:"batch_flush_rows"`
	BatchFlushBytes  int           `koanf:"batch_flush_bytes"`
	BatchFlushPeriod time.Duration `koanf:"batch_flush_period"`
	// SpillDir keeps the batches that fail to insert. The default is
	// storage.path/spill.
	SpillDir      string `koanf:"spill_dir"`
	SpillMaxBytes int64  `koanf:"spill_max_bytes"`
}

type PostgresConfig struct {
	DSN string `koanf:"dsn"`
	// Password wins over a password in DSN.
	Password     string `koanf:"password"`
	PasswordFile string `koanf:"password_file"`
	MaxConns     int    `koanf:"max_conns"`
}

type AuthConfig struct {
	// BootstrapToken, if set, is installed as the initial admin user
	// token at first boot. Rotated out afterwards.
	BootstrapToken string `koanf:"bootstrap_token"`
}

type StorageConfig struct {
	Path string `koanf:"path"`
}

type IngestConfig struct {
	MaxBodyBytes int64 `koanf:"max_body_bytes"`
}

type LogConfig struct {
	Level  string `koanf:"level"`
	Format string `koanf:"format"`
}

// NewLogger writes to stdout at the configured level and format.
func (c LogConfig) NewLogger() *slog.Logger {
	var level slog.Level
	switch c.Level {
	case "debug":
		level = slog.LevelDebug
	case "warn":
		level = slog.LevelWarn
	case "error":
		level = slog.LevelError
	default:
		level = slog.LevelInfo
	}
	opts := &slog.HandlerOptions{Level: level}
	if c.Format == "text" {
		return slog.New(slog.NewTextHandler(os.Stdout, opts))
	}
	return slog.New(slog.NewJSONHandler(os.Stdout, opts))
}

// NotifyConfig is for the alert channels. The channels themselves are in
// the store, one set for each org.
type NotifyConfig struct {
	// BlockPrivateTargets refuses webhook targets with a loopback,
	// private, link-local or CGNAT address. Set it when users that you
	// do not trust can add channels (the cloud).
	BlockPrivateTargets bool       `koanf:"block_private_targets"`
	SMTP                SMTPConfig `koanf:"smtp"`
}

// SMTPConfig is the mail server of the email channel. With no host, the
// email channel is off.
type SMTPConfig struct {
	Host         string `koanf:"host"`
	Port         int    `koanf:"port"`
	User         string `koanf:"user"`
	Password     string `koanf:"password"`
	PasswordFile string `koanf:"password_file"`
	From         string `koanf:"from"`
	// TLS is starttls (the default), tls (implicit, port 465) or none.
	TLS string `koanf:"tls"`
}

type CloudConfig struct {
	Managed bool `koanf:"managed"`
}

// Load resolves configuration from YAML + env. Path may be empty.
func Load(path string) (*Config, error) {
	k, err := load(path)
	if err != nil {
		return nil, err
	}

	var cfg Config
	if err := k.Unmarshal("", &cfg); err != nil {
		return nil, fmt.Errorf("unmarshal: %w", err)
	}

	if err := cfg.resolveSecrets(); err != nil {
		return nil, err
	}
	if cfg.HTTP.CORSAllowCredentials && slices.Contains(cfg.HTTP.CORSAllowOrigins, "*") {
		return nil, errors.New("http.cors_allow_credentials needs explicit http.cors_allow_origins, not \"*\"")
	}
	if cfg.Stream.LiveInterval < time.Second {
		return nil, errors.New("stream.live_interval must be 1s or more")
	}
	if cfg.Stream.IdleInterval < cfg.Stream.LiveInterval {
		return nil, errors.New("stream.idle_interval must not be under stream.live_interval")
	}
	if cfg.Stream.MaxLeasesPerUser < 0 {
		return nil, errors.New("stream.max_leases_per_user must not be negative")
	}
	switch cfg.Stream.Compression {
	case "off", "no_context_takeover":
	default:
		return nil, fmt.Errorf("stream.compression %q must be off or no_context_takeover", cfg.Stream.Compression)
	}
	cfg.MCP.ResourceURL = strings.TrimRight(cfg.MCP.ResourceURL, "/")
	if err := cfg.MCP.validate(); err != nil {
		return nil, err
	}
	if err := cfg.Cleanup.normalize(); err != nil {
		return nil, err
	}
	if cfg.Assistant, err = loadAssistant(os.Getenv); err != nil {
		return nil, err
	}
	if err := cfg.Assistant.Validate(); err != nil {
		return nil, err
	}
	if cfg.Assistant.Model != "" && !cfg.Assistant.Enabled() {
		slog.Warn("assistant is off: no API key", "assistant", cfg.Assistant)
	}
	if cfg.ClickHouse.SpillDir == "" {
		cfg.ClickHouse.SpillDir = filepath.Join(cfg.Storage.Path, "spill")
	}
	return &cfg, nil
}

// LoadSection reads the key from the same YAML file and env as Load into
// out, for config that only an extension knows. An example is the key
// "cloud" of the managed cloud.
func LoadSection(path, key string, out any) error {
	k, err := load(path)
	if err != nil {
		return err
	}
	if err := k.Unmarshal(key, out); err != nil {
		return fmt.Errorf("unmarshal %s: %w", key, err)
	}
	return nil
}

func load(path string) (*koanf.Koanf, error) {
	k := koanf.New(".")
	setDefaults(k)
	if path != "" {
		if err := k.Load(file.Provider(path), yaml.Parser()); err != nil {
			return nil, fmt.Errorf("load config file %q: %w", path, err)
		}
	}
	// TT_FOO_BAR → foo.bar
	if err := k.Load(env.Provider("TT_", ".", func(s string) string {
		s = strings.TrimPrefix(s, "TT_")
		s = strings.ToLower(s)
		return strings.ReplaceAll(s, "__", ".")
	}), nil); err != nil {
		return nil, fmt.Errorf("load env: %w", err)
	}
	return k, nil
}

func setDefaults(k *koanf.Koanf) {
	_ = k.Set("http.addr", ":8080")
	_ = k.Set("http.read_timeout", "30s")
	_ = k.Set("http.write_timeout", "30s")
	_ = k.Set("http.shutdown_timeout", "10s")
	_ = k.Set("http.cors_allow_origins", []string{"*"})
	_ = k.Set("http.rate_limit_rps", 100)
	_ = k.Set("http.ingest_rate_limit_rps", 1000)
	_ = k.Set("http.api_key_rate_limit_rps", 5)
	_ = k.Set("http.api_key_rate_limit_burst", 20)

	_ = k.Set("clickhouse.addr", "clickhouse:9000")
	_ = k.Set("clickhouse.database", "towertail")
	_ = k.Set("clickhouse.user", "towertail")
	_ = k.Set("clickhouse.dial_timeout", "5s")
	_ = k.Set("clickhouse.max_open_conns", 16)
	_ = k.Set("clickhouse.max_idle_conns", 4)
	_ = k.Set("clickhouse.conn_max_lifetime", "10m")
	_ = k.Set("clickhouse.batch_flush_rows", 5000)
	_ = k.Set("clickhouse.batch_flush_bytes", 1048576)
	_ = k.Set("clickhouse.batch_flush_period", "1s")
	_ = k.Set("clickhouse.spill_max_bytes", 1<<30)

	_ = k.Set("postgres.max_conns", 10)

	_ = k.Set("storage.path", "/var/lib/towertail")

	_ = k.Set("ingest.max_body_bytes", 16*1024*1024)

	_ = k.Set("log.level", "info")
	_ = k.Set("log.format", "json")

	_ = k.Set("stream.legacy_samples", true)
	_ = k.Set("stream.live_interval", "5s")
	_ = k.Set("stream.idle_interval", "10s")
	_ = k.Set("stream.compression", "no_context_takeover")

	_ = k.Set("mcp.enabled", true)

	_ = k.Set("cloud.managed", false)

	_ = k.Set("notify.smtp.port", 587)
	_ = k.Set("notify.smtp.tls", "starttls")
}

func (c *Config) resolveSecrets() error {
	if c.ClickHouse.Password == "" && c.ClickHouse.PasswordFile != "" {
		b, err := os.ReadFile(c.ClickHouse.PasswordFile)
		if err != nil {
			return fmt.Errorf("read clickhouse password file: %w", err)
		}
		c.ClickHouse.Password = strings.TrimSpace(string(b))
	}
	if c.Notify.SMTP.Password == "" && c.Notify.SMTP.PasswordFile != "" {
		b, err := os.ReadFile(c.Notify.SMTP.PasswordFile)
		if err != nil {
			return fmt.Errorf("read smtp password file: %w", err)
		}
		c.Notify.SMTP.Password = strings.TrimSpace(string(b))
	}
	if c.Postgres.Password == "" && c.Postgres.PasswordFile != "" {
		b, err := os.ReadFile(c.Postgres.PasswordFile)
		if err != nil {
			return fmt.Errorf("read postgres password file: %w", err)
		}
		c.Postgres.Password = strings.TrimSpace(string(b))
	}
	return nil
}
