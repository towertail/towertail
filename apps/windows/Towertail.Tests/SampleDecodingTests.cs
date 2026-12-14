using FluentAssertions;
using Towertail.WinUI.State;
using Towertail.Tests.Helpers;
using Xunit;

namespace Towertail.Tests;

public sealed class SampleDecodingTests
{
    [Fact]
    public void DecodesGoldenSample()
    {
        var json = ReleaseFixture.ReadSampleV1();
        var sample = SampleCodec.Decode(json);

        sample.V.Should().Be(1);
        sample.Host.Name.Should().Be("db-primary");
        sample.Host.Os.Should().Be("linux");
        sample.Host.Arch.Should().Be("arm64");
        sample.Cpu.Pct.Should().BeApproximately(42.3, 0.0001);
        sample.Cpu.Cores.Should().Be(8);
        sample.Mem.Total.Should().Be(16777216000);
        sample.Disks.Should().HaveCount(2);
        sample.Net.Should().NotBeNull();
        sample.Net!.RxBps.Should().Be(3355443);
        sample.Procs.Should().NotBeNull();
        sample.Procs!.Items.Should().HaveCount(2);
        sample.Procs.Items[0].ReadBytes.Should().Be(58720256);
        sample.Procs.Items[1].ReadBytes.Should().BeNull("omitted read_bytes should decode as null, not 0");
        sample.Procs.Items[0].Parent.Should().Be("systemd");
        sample.Procs.Items[0].ReadBps.Should().Be(1048576);
        sample.Procs.Items[0].WriteBps.Should().Be(262144);
        sample.Procs.Items[1].Cwd.Should().Be("/srv/app/web");
        sample.Procs.Items[1].Repo.Should().Be("/srv/app");
        sample.Procs.Items[1].Parent.Should().Be("pm2");
        sample.Procs.Items[1].ReadBps.Should().BeNull();
        sample.Procs.Items[0].GpuPct.Should().BeNull("omitted gpu_pct should decode as null");
        sample.Procs.Items[1].GpuPct.Should().BeApproximately(3.4, 0.0001);
        sample.DiskIo!.Devices.Should().HaveCount(1);
        sample.Ports!.Items.Should().HaveCount(2);
        sample.Health!.Zombies.Should().Be(219);
        sample.Health.MemPressurePct.Should().Be(58);
        sample.Health.Nfs!.SourceList[0].Source.Should().Be("OrbStack");
        sample.Health.Nfs.SourceList[0].MountsPerH.Should().Be(1408);
        sample.Health.Nfs.SourceList[0].ResetsPerH.Should().Be(1402);
        sample.Health.Crashes!.Panics7d.Should().Be(1);
        sample.Health.Crashes.Panics![0].Kext.Should().Be("com.apple.filesystems.nfs");
        sample.Health.Docker!.Runtime!.Name.Should().Be("orbstack");
        sample.Health.Docker.Runtime.Answers.Should().BeTrue();
    }

    [Fact]
    public void DecodesProcFolderFields()
    {
        var json = """{"v":1,"ts":"2026-04-20T12:00:00Z","host":{"name":"h","os":"linux","arch":"arm64","kernel":"6","uptime_s":1,"sampler":"x"},"cpu":{"pct":0,"load_1":0,"load_5":0,"load_15":0,"cores":1},"mem":{"used":1,"total":2},"swap":{"used":0,"total":0},"procs":{"total":2,"visible":2,"root":false,"top_n":20,"items":[{"pid":812,"ppid":700,"name":"node","cpu_pct":85,"rss":1000,"cwd":"/home/u/.wt/sling-40/sling","repo":"/home/u/.wt/sling-40/sling","parent":"zsh","read_bps":0,"write_bps":4096},{"pid":1,"name":"init","cpu_pct":0,"rss":1}]},"errors":[]}""";
        var items = SampleCodec.Decode(json).Procs!.Items;

        items[0].Cwd.Should().Be("/home/u/.wt/sling-40/sling");
        items[0].Repo.Should().Be("/home/u/.wt/sling-40/sling");
        items[0].Parent.Should().Be("zsh");
        items[0].ReadBps.Should().Be(0, "a zero rate is not a missing rate");
        items[0].WriteBps.Should().Be(4096);
        items[1].Cwd.Should().BeNull();
        items[1].Repo.Should().BeNull();
        items[1].Parent.Should().BeNull();
        items[1].ReadBps.Should().BeNull();
    }

    [Fact]
    public void RejectsNewerSchemaVersion()
    {
        var json = """{"v":2,"ts":"2026-04-20T12:00:00Z","host":{"name":"h","os":"linux","arch":"arm64","kernel":"6","uptime_s":1,"sampler":"x"},"cpu":{"pct":0,"load_1":0,"load_5":0,"load_15":0,"cores":1},"mem":{"used":1,"total":2},"swap":{"used":0,"total":0},"errors":[]}""";
        var act = () => SampleCodec.Decode(json);
        act.Should().Throw<Exception>();
    }

    [Fact]
    public void TolerantesUnknownFields()
    {
        var json = """{"v":1,"extra":"foo","ts":"2026-04-20T12:00:00.000Z","host":{"name":"h","os":"linux","arch":"arm64","kernel":"6","uptime_s":1,"sampler":"x","future":true},"cpu":{"pct":0,"load_1":0,"load_5":0,"load_15":0,"cores":1},"mem":{"used":1,"total":2},"swap":{"used":0,"total":0},"errors":[]}""";
        var sample = SampleCodec.Decode(json);
        sample.V.Should().Be(1);
    }

    [Fact]
    public void AcceptsFractionalAndNonFractionalIsoTimestamps()
    {
        var withFrac = """{"v":1,"ts":"2026-04-20T12:00:00.500Z","host":{"name":"h","os":"linux","arch":"arm64","kernel":"6","uptime_s":1,"sampler":"x"},"cpu":{"pct":0,"load_1":0,"load_5":0,"load_15":0,"cores":1},"mem":{"used":1,"total":2},"swap":{"used":0,"total":0},"errors":[]}""";
        var noFrac = """{"v":1,"ts":"2026-04-20T12:00:00Z","host":{"name":"h","os":"linux","arch":"arm64","kernel":"6","uptime_s":1,"sampler":"x"},"cpu":{"pct":0,"load_1":0,"load_5":0,"load_15":0,"cores":1},"mem":{"used":1,"total":2},"swap":{"used":0,"total":0},"errors":[]}""";
        SampleCodec.Decode(withFrac).Ts.Millisecond.Should().Be(500);
        SampleCodec.Decode(noFrac).V.Should().Be(1);
    }

    [Fact]
    public void DecodesAgentsBlock()
    {
        var sample = AgentFixtures.Sample();
        var agents = sample.Agents!;
        agents.Total.Should().Be(36);
        agents.Active.Should().Be(5);
        agents.Items.Should().HaveCount(5);
        var first = agents.Items[0];
        first.Pid.Should().Be(62092);
        first.StartTs.Should().Be(new DateTime(2026, 12, 1, 14, 40, 8, DateTimeKind.Utc));
        first.Session!.Title.Should().Be("Synthetic session alpha");
        first.Session.Model.Should().Be("test-model-1");
        first.PrimaryDriver!.Kind.Should().Be("orca");
        first.PrimaryDriver.Label.Should().Be("demo-workspace");
        first.Top!.Pid.Should().Be(69924);
        first.IsSubAgent.Should().BeFalse();
        agents.Items[1].IsSubAgent.Should().BeTrue();
        agents.Items[1].Session!.Title.Should().BeNull();
        agents.Items[1].DisplayTitle.Should().Be("claude 62300");
        agents.Items[3].PrimaryDriver!.Kind.Should().Be("tmux");
        agents.Items[3].Drivers![0].Label.Should().Be("deploy from 203.0.113.7");
        agents.Over.Should().BeNull();
        agents.Idle.Count.Should().Be(31);
        agents.Idle.Items.Should().HaveCount(2);
        agents.Idle.Items![0].Driver.Should().Be("orca");
        agents.Idle.Items[1].ParentPid.Should().Be(40001);
        sample.Procs!.Items.Single(p => p.Pid == 69924).AgentPid.Should().Be(62092);
        sample.Procs.Items.Single(p => p.Pid == 1).AgentPid.Should().BeNull();
    }

    [Fact]
    public void SampleWithoutAgentsDecodes()
    {
        var json = """{"v":1,"ts":"2026-04-20T12:00:00Z","host":{"name":"h","os":"linux","arch":"arm64","kernel":"6.6","uptime_s":1,"sampler":"x"},"cpu":{"pct":10,"load_1":0,"load_5":0,"load_15":0,"cores":4},"mem":{"used":1,"total":2},"swap":{"used":0,"total":0},"procs":{"root":false,"top_n":1,"total":1,"visible":1,"items":[{"pid":5,"name":"a","cpu_pct":1,"rss":2}]},"errors":[]}""";
        var sample = SampleCodec.Decode(json);
        sample.Agents.Should().BeNull();
        sample.Procs!.Items[0].AgentPid.Should().BeNull();
    }

    /// <summary>The new blocks of sampler 1.9.0, as in its docs/wire-format.md.</summary>
    [Fact]
    public void DecodesSamplerHealthBlocks()
    {
        var json = """
            {"v":1,"ts":"2026-04-20T19:04:13.252Z","host":{"name":"h","os":"linux","arch":"arm64","kernel":"6","uptime_s":1,"sampler":"x"},
             "cpu":{"pct":0,"load_1":0,"load_5":0,"load_15":0,"cores":1},"mem":{"used":1,"total":2},"swap":{"used":0,"total":0},
             "disks":[{"mount":"/","fs":"ext4","used":1,"total":2,"volumes":["/mnt/shared"]},{"mount":"/data","fs":"xfs","used":1,"total":2}],
             "health":{"procs":802,
               "mounts":{"local":3,"network":3,"virtual":12,"network_by_type":{"nfs":2,"cifs":1}},
               "docker":{"collected_ts":"2026-04-20T19:04:12.000Z","volumes":23,"volumes_unused":4,"images":34,"images_unused":24,
                 "containers":17,"containers_stopped":15,"build_cache":126,
                 "reclaimable":{"volumes":4909358876,"images":14433665111,"containers":666881273,"build_cache":6930850582,"total":26940755742}},
               "sampler":{"sample_ms":904,"timeouts_10m":1,"timeout_collectors":["ports"],"collectors":[
                 {"name":"cpu","tier":1,"took_ms":502,"result":"ok","last_ts":"2026-04-20T19:04:13.252Z"},
                 {"name":"ports","tier":2,"took_ms":3000,"result":"timeout","last_ts":"2026-04-20T19:03:58.100Z"},
                 {"name":"docker","tier":2,"took_ms":229,"result":"off"}]}},
             "skipped":[{"collector":"ports","reason":"timeout","last_ts":"2026-04-20T19:41:55.001Z"},{"collector":"procs","reason":"busy"}],
             "errors":[]}
            """;
        var s = SampleCodec.Decode(json);

        var h = s.Health!;
        h.Mounts.Should().NotBeNull();
        (h.Mounts!.Local, h.Mounts.Network, h.Mounts.Virtual).Should().Be((3, 3, 12));
        h.Mounts.NetworkByType.Should().Contain("nfs", 2).And.Contain("cifs", 1);
        h.Docker!.VolumesUnused.Should().Be(4);
        h.Docker.ContainersStopped.Should().Be(15);
        h.Docker.Reclaimable.Total.Should().Be(26940755742);
        h.Docker.Error.Should().BeNull();
        h.Sampler!.SampleMs.Should().Be(904);
        h.Sampler.Timeouts10m.Should().Be(1);
        h.Sampler.TimeoutCollectors.Should().Equal("ports");
        h.Sampler.Collectors.Should().HaveCount(3);
        h.Sampler.Collectors![1].Should().Be(new CollectorRun("ports", 2, 3000, "timeout", new DateTime(2026, 4, 20, 19, 3, 58, 100, DateTimeKind.Utc)));
        h.Sampler.Collectors[2].LastTs.Should().BeNull();
        s.Skipped.Should().HaveCount(2);
        s.Skipped![0].Should().Be(new SkippedCollector("ports", "timeout", new DateTime(2026, 4, 20, 19, 41, 55, 1, DateTimeKind.Utc)));
        s.Skipped[1].LastTs.Should().BeNull();
        s.Disks![0].Volumes.Should().Equal("/mnt/shared");
        s.Disks[1].Volumes.Should().BeNull();
    }

    [Fact]
    public void DecodesNfsCrashesAndRuntime()
    {
        var json = """
            {"v":1,"ts":"2026-12-14T09:00:00.000Z","host":{"name":"h","os":"darwin","arch":"arm64","kernel":"24","uptime_s":1,"sampler":"x"},
             "cpu":{"pct":0,"load_1":0,"load_5":0,"load_15":0,"cores":1},"mem":{"used":1,"total":2},"swap":{"used":0,"total":0},
             "health":{"procs":10,
               "docker":{"collected_ts":"2026-12-14T09:00:00.000Z","volumes":0,"volumes_unused":0,"images":0,"images_unused":0,
                 "containers":0,"containers_stopped":0,"build_cache":0,
                 "reclaimable":{"volumes":0,"images":0,"containers":0,"build_cache":0,"total":0},
                 "runtime":{"name":"orbstack","state":"running","socket":"~/.orbstack/run/docker.sock","answers":true}},
               "nfs":{"window_s":600,"log":true,"sources":[
                 {"source":"OrbStack","mounts_per_h":1408,"resets_per_h":1402},
                 {"source":"nas01","mounts_per_h":0,"resets_per_h":0,"not_responding_per_h":6}]},
               "crashes":{"panics_7d":1,"panics":[{"ts":"2026-12-14T06:28:38.000Z","message":"Some one has grabbed a ref 1 @nfs_vfsops.c:4912",
                 "kext":"com.apple.filesystems.nfs","uptime_s":466590,"os_version":"macOS 15.7.3 (24G419)","incident":"3D5D","file":"panic-full.panic"}]}},
             "errors":[]}
            """;
        var h = SampleCodec.Decode(json).Health!;

        h.Docker!.Runtime.Should().Be(new DockerRuntime("orbstack", "running", "~/.orbstack/run/docker.sock", true));
        h.Docker.Runtime!.Title.Should().Be("OrbStack");
        h.Nfs!.Log.Should().BeTrue();
        h.Nfs.WindowS.Should().Be(600);
        h.Nfs.SourceList.Should().HaveCount(2);
        h.Nfs.SourceList[0].Should().Be(new NfsSource("OrbStack", 1408, 1402));
        h.Nfs.SourceList[1].NotRespondingPerH.Should().Be(6);
        h.Nfs.WorstMounts.Should().Be(1408);
        h.Crashes!.Panics7d.Should().Be(1);
        h.Crashes.IsRead.Should().BeTrue();
        var p = h.Crashes.PanicList.Single();
        p.Kext.Should().Be("com.apple.filesystems.nfs");
        p.UptimeS.Should().Be(466590);
        p.IsNfs.Should().BeTrue();
        p.Date.Should().Be(new DateTime(2026, 12, 14, 6, 28, 38, DateTimeKind.Utc));
    }

    [Fact]
    public void OldSampleHasNoNfsBlocks()
    {
        var h = SampleCodec.Decode("""{"v":1,"ts":"2026-04-20T19:04:13.252Z","host":{"name":"h","os":"linux","arch":"arm64","kernel":"6","uptime_s":1,"sampler":"x"},"cpu":{"pct":0,"load_1":0,"load_5":0,"load_15":0,"cores":1},"mem":{"used":1,"total":2},"swap":{"used":0,"total":0},"health":{"procs":3},"errors":[]}""").Health!;
        h.Nfs.Should().BeNull();
        h.Crashes.Should().BeNull();
    }

    /// <summary>The cloud health brief sends an empty collected_ts and no collectors.</summary>
    [Fact]
    public void DecodesCloudHealthBrief()
    {
        var json = """{"procs":5,"inodes":0.4,"docker":{"collected_ts":"","volumes":1,"volumes_unused":1,"images":0,"images_unused":0,"containers":0,"containers_stopped":0,"build_cache":0,"reclaimable":{"volumes":0,"images":0,"containers":0,"build_cache":0,"total":0}},"sampler":{"sample_ms":500,"timeouts_10m":0}}""";
        var b = System.Text.Json.JsonSerializer.Deserialize<Towertail.WinUI.Backend.HealthBrief>(json, SampleCodec.Options)!;
        b.Inodes.Should().Be(0.4);
        b.Info.Docker!.CollectedTs.Should().BeEmpty();
        b.Info.Sampler!.Collectors.Should().BeNull();
    }
}
