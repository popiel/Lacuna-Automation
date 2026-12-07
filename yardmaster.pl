#!/usr/bin/perl
use strict;
use warnings;

use FindBin;
BEGIN {
  @INC = (@INC, $FindBin::RealBin, "$FindBin::RealBin/local/lib/perl5");
}

use Client;
use Exception::Class ();
use Getopt::Long;
use JSON::XS ();

autoflush STDOUT 1;
autoflush STDERR 1;

# ---------------------------------------------------------------------------
# yardmaster.pl - empire fleet maintenance: keep configured ship types
# stocked (docked or building) empire-wide, building shortfalls at the
# yards best able to complete them soon.
#
# Spec: specs/yardmaster.md.
#
# All logic lives on the Yardmaster class; an instance receives its
# Client, output wrapper, and parsed CLI arguments via the constructor,
# so tests inject fakes and no state leaks between them.  There are no
# script globals - even the CLI parsing lives in package main.
# ---------------------------------------------------------------------------

package Yardmaster;

use Carp;
use List::Util qw(max sum);

my @RESOURCES = qw(food ore water energy);

sub new {
  my ($class, %args) = @_;
  my $cli = $args{args} || {};
  Carp::croak("Yardmaster->new requires a client") unless $args{client};
  Carp::croak("Yardmaster->new requires an output wrapper") unless $args{out};
  my $self = bless {
    client         => $args{client},
    out            => $args{out},
    fleet_file     => $cli->{fleet_file},
    ships          => $cli->{ships} || [],
    bodies         => $cli->{bodies} || [],
    max_build_time => ($cli->{max_build_time} || 7200) + 0,
    noaction       => ($cli->{noaction} || 0) + 0,
    planets        => {},
    body           => {},
    yard           => {},
    skipped        => 0,
  }, $class;
  return $self;
}

sub run {
  my $self = shift;
  my $fleet = $self->load_fleet;
  my $body_ids = $self->resolve_bodies;
  return unless $body_ids;
  $self->scan_bodies($body_ids);
  unless (%{ $self->{body} }) {
    $self->{out}->emit("no usable bodies (each needs a Space Port and a Shipyard)");
    return;
  }
  my $counts = $self->fleet_counts($fleet);
  my $plan = $self->plan_all($fleet, $counts);
  my ($built, $failed) = $self->execute_builds($plan);
  $self->summary($fleet, $counts, $built, $failed);
  return $plan;
}

# --- fleet configuration --------------------------------------------------

sub parse_ship_spec {
  my ($class, $spec) = @_;
  my ($type, $count) = $spec =~ /^\s*([A-Za-z]\w*)\s*=\s*(\d+)\s*\z/;
  die "Invalid --ship spec '$spec' (expected type=N)\n" unless defined $type;
  return ($type, $count + 0);
}

sub parse_duration {
  my ($class, $spec) = @_;
  return $1 + 0            if $spec =~ /^(\d+)\s?s(?:econds?)?\z/;
  return ($1 + 0) * 60     if $spec =~ /^(\d+)\s?m(?:inutes?)?\z/;
  return ($1 + 0) * 3600   if $spec =~ /^(\d+)\s?h(?:ours?)?\z/;
  return ($1 + 0) * 86400  if $spec =~ /^(\d+)\s?d(?:ays?)?\z/;
  die "Invalid duration '$spec' (expected NNs, NNm, NNh, or NNd)\n";
}

sub load_fleet {
  my $self = shift;
  my %fleet;
  my $file = $self->{fleet_file};
  if (defined $file && length $file && -f $file) {
    my $data = $self->read_fleet_json($file);
    die "Fleet file $file must map ship types to target counts\n"
      unless ref $data eq 'HASH';
    for my $type (sort keys %$data) {
      my $count = $data->{$type};
      die "Fleet file $file: target for '$type' must be a non-negative integer\n"
        unless defined $count && !ref $count && $count =~ /^\d+$/;
      $fleet{$type} = $count + 0;
    }
  }
  else {
    $self->{out}->emit_debug("fleet file " . (defined $file ? $file : "(none)")
                             . " not found; using --ship specs only");
  }
  for my $spec (@{ $self->{ships} || [] }) {
    my ($type, $count) = $self->parse_ship_spec($spec);
    $fleet{$type} = $count;
  }
  die "No ship targets configured: pass --ship type=N and/or a --fleet file\n"
    unless %fleet;
  return \%fleet;
}

sub read_fleet_json {
  my ($self, $file) = @_;
  open my $fh, '<', $file or die "Can't read fleet file $file: $!\n";
  my $content = do { local $/; <$fh> };
  close $fh;
  my $data = eval { JSON::XS->new->decode($content) };
  die "Fleet file $file is not valid JSON: $@\n" if $@;
  return $data;
}

# --- world scan -------------------------------------------------------------

sub resolve_bodies {
  my $self = shift;
  my $status = eval { $self->{client}->empire_status };
  if (my $e = Exception::Class->caught('LacunaRPCException')) {
    $self->{out}->emit("$e");
    return;
  }
  die $@ if $@;
  my $planets = $status->{planets} || {};
  $self->{planets} = $planets;
  my @ids;
  if (@{ $self->{bodies} }) {
    my %seen;
    for my $pattern (@{ $self->{bodies} }) {
      my $regex = eval { qr/$pattern/ };
      die "Invalid --body pattern '$pattern': $@\n" if $@;
      my @hits = grep { ($planets->{$_} || '') =~ $regex } keys %$planets;
      die "--body pattern '$pattern' matches no bodies\n" unless @hits;
      $seen{$_} = 1 for @hits;
    }
    @ids = keys %seen;
  }
  else {
    @ids = keys %$planets;
  }
  @ids = sort { ($planets->{$a} || $a) cmp ($planets->{$b} || $b) } @ids;
  return \@ids;
}

sub scan_bodies {
  my ($self, $body_ids) = @_;
  $self->{body} = {};
  $self->{yard} = {};
  $self->{skipped} = 0;
  for my $body_id (@$body_ids) {
    my $name = $self->{planets}{$body_id} || $body_id;

    my $buildings = eval {
      [ [ $self->{client}->find_building($body_id, "Space Port") ],
        [ $self->{client}->find_building($body_id, "Shipyard") ] ];
    };
    if (my $e = Exception::Class->caught('LacunaRPCException')) {
      $self->{out}->emit("$name: scan failed: " . $e->text);
      $self->{skipped}++;
      next;
    }
    die $@ if $@;
    my @ports = @{ $buildings->[0] };
    my @yards = @{ $buildings->[1] };
    unless (@ports && @yards) {
      $self->{out}->emit_debug("$name: skipped (needs a Space Port and a Shipyard)");
      $self->{skipped}++;
      next;
    }

    my $ok = eval {
      my $ships = $self->{client}->port_all_ships($body_id);
      my $status = $self->{client}->estimated_body_status($body_id);
      unless ($status) {
        $status = $self->{client}->body_status($body_id);
      }
      my $rows = $ships->{ships} || [];
      my $docks_free = 2 * (sum(map { $_->{level} || 0 } @ports) || 0) - scalar(@$rows);
      $self->{body}{$body_id} = {
        body_id    => $body_id,
        name       => $name,
        ships      => $rows,
        docks_free => $docks_free > 0 ? $docks_free : 0,
        status     => $status,
      };
      for my $yard (sort { ($a->{id} || 0) <=> ($b->{id} || 0) } @yards) {
        my $queue = $self->{client}->yard_queue($yard->{id});
        my $buildable = $self->{client}->yard_buildable($yard->{id});
        my $rows_building = $queue->{ships_building} || [];
        my $building = sum(map { ($_->{quantity} // 1) } @$rows_building) || 0;
        my $work_done = time();
        for my $entry (@$rows_building) {
          my $done = Client::parse_time($entry->{date_completed});
          $work_done = $done if $done && $done > $work_done;
        }
        my $queue_room = ($yard->{level} || 0) - $building;
        $self->{yard}{$yard->{id}} = {
          yard_id        => $yard->{id},
          body_id        => $body_id,
          x              => $yard->{x},
          y              => $yard->{y},
          level          => $yard->{level},
          ships_building => $rows_building,
          work_done      => $work_done,
          queue_room     => $queue_room > 0 ? $queue_room : 0,
          buildable      => ($buildable && $buildable->{buildable}) || {},
        };
      }
      1;
    };
    if (my $e = Exception::Class->caught('LacunaRPCException')) {
      $self->{out}->emit("$name: scan failed: " . $e->text);
      $self->{skipped}++;
      delete $self->{body}{$body_id};
      for my $yard_id (keys %{ $self->{yard} }) {
        delete $self->{yard}{$yard_id}
          if $self->{yard}{$yard_id}{body_id} == $body_id;
      }
      next;
    }
    die $@ if $@;
  }
  return;
}

# --- fleet counting ---------------------------------------------------------

sub fleet_counts {
  my ($self, $fleet) = @_;
  my %counts;
  for my $type (keys %$fleet) {
    my $docked = 0;
    for my $body (values %{ $self->{body} }) {
      $docked += scalar grep { ($_->{type} || '') eq $type && ($_->{task} || '') eq 'Docked' }
                        @{ $body->{ships} || [] };
    }
    my $building = 0;
    for my $yard (values %{ $self->{yard} }) {
      $building += ($_->{quantity} // 1)
        for grep { ($_->{type} || '') eq $type } @{ $yard->{ships_building} || [] };
    }
    $counts{$type} = {
      docked   => $docked,
      building => $building,
      have     => $docked + $building,
    };
  }
  return \%counts;
}

# --- placement ---------------------------------------------------------------

# The buildable-table entry (cost etc.) for a type from any managed yard.
sub type_buildable {
  my ($self, $type) = @_;
  for my $yard_id (sort { $a <=> $b } keys %{ $self->{yard} }) {
    my $entry = $self->{yard}{$yard_id}{buildable}{$type};
    return $entry if $entry && $entry->{cost};
  }
  return;
}

sub placement_state {
  my $self = shift;
  my $now = time();
  my (%bodies, %body_names);
  for my $body_id (sort { $self->{body}{$a}{name} cmp $self->{body}{$b}{name} }
                   keys %{ $self->{body} }) {
    my $body = $self->{body}{$body_id};
    $body_names{$body_id} = $body->{name};
    my $status = $body->{status} || {};
    # A snapshot carrying _time has not been advanced by its production
    # rates yet (the body_status fallback path); estimated_body_status
    # already did so and carries no _time.  Never advance twice.
    my $elapsed = defined $status->{_time} ? max(0, $now - $status->{_time}) : 0;
    my %stores;
    for my $res (@RESOURCES) {
      my $stored = $status->{"${res}_stored"} // 0;
      if ($elapsed && defined $status->{"${res}_hour"}) {
        $stored += $status->{"${res}_hour"} * $elapsed / 3600;
        $stored = 0 if $stored < 0;
        $stored = $status->{"${res}_capacity"}
          if defined $status->{"${res}_capacity"} && $stored > $status->{"${res}_capacity"};
      }
      $stores{$res} = int($stored);
    }
    $bodies{$body_id} = { docks_free => $body->{docks_free}, stores => \%stores };
  }
  my @yards;
  for my $yard_id (sort { $a <=> $b } keys %{ $self->{yard} }) {
    my $yard = $self->{yard}{$yard_id};
    push @yards, {
      yard_id    => $yard_id + 0,
      body_id    => $yard->{body_id} + 0,
      work_done  => $yard->{work_done},
      queue_room => $yard->{queue_room},
      buildable  => $yard->{buildable},
    };
  }
  return {
    now        => $now,
    cutoff     => $now + $self->{max_build_time},
    body_names => \%body_names,
    yards      => \@yards,
    bodies     => \%bodies,
  };
}

# Pure placement: distribute $need ships of $type across the yards in
# $state, respecting buildability, per-yard queue capacity, per-body dock
# space, estimated stores, and the completion cutoff.  Mutates $state -
# the running decrements are how later types see earlier assignments -
# and returns per-yard assignments plus the unmet remainder.
sub plan_builds {
  my ($class, $state, $type, $need, $cost) = @_;
  $cost ||= {};
  my $seconds = $cost->{seconds} || 0;
  my %by_id = map { $_->{yard_id} => $_ } @{ $state->{yards} };
  my %assigned;
  my $unmet = 0;
  for my $n (1 .. $need) {
    my ($winner, $winner_done);
    for my $yard (@{ $state->{yards} }) {
      my $entry = $yard->{buildable} ? $yard->{buildable}{$type} : undef;
      next unless $entry && $entry->{can};
      next unless $yard->{queue_room} > 0;
      my $body = $state->{bodies}{ $yard->{body_id} };
      next unless $body && $body->{docks_free} > 0;
      my $affordable = 1;
      for my $res (@RESOURCES) {
        my $unit = $cost->{$res} or next;
        if (($body->{stores}{$res} // 0) < $unit) { $affordable = 0; last; }
      }
      next unless $affordable;
      my $done = $yard->{work_done} + $seconds;
      next if $done > $state->{cutoff};
      if (!defined($winner_done) || $done < $winner_done) {
        $winner = $yard;
        $winner_done = $done;
      }
    }
    unless ($winner) {
      $unmet = $need - $n + 1;
      last;
    }
    $winner->{work_done} = $winner_done;
    $winner->{queue_room}--;
    $winner->{completion} = $winner_done;
    my $body = $state->{bodies}{ $winner->{body_id} };
    $body->{docks_free}--;
    for my $res (@RESOURCES) {
      $body->{stores}{$res} -= ($cost->{$res} || 0);
    }
    $assigned{ $winner->{yard_id} }++;
  }
  my @assignments = map {
    +{
      yard_id    => $_,
      body_id    => $by_id{$_}{body_id},
      count      => $assigned{$_},
      completion => $by_id{$_}{completion},
    },
  } sort { $a <=> $b } keys %assigned;
  return (\@assignments, $unmet);
}

# Why a given yard cannot take the next ship of $type right now: the
# first gate that fails, in gate-check order.  Returns undef when the
# yard passes (called only when a shortfall went unmet).
sub blocking_reason {
  my ($class, $yard, $body, $type, $cost, $state) = @_;
  $cost ||= {};
  my $entry = $yard->{buildable} ? $yard->{buildable}{$type} : undef;
  unless ($entry && $entry->{can}) {
    return "not buildable" . ($entry && $entry->{reason} ? ": " . $entry->{reason}[1] : "");
  }
  return "queue full" if $yard->{queue_room} <= 0;
  return "docks full" unless $body && $body->{docks_free} > 0;
  for my $res (@RESOURCES) {
    my $unit = $cost->{$res} or next;
    return "can't afford ($res)" if ($body->{stores}{$res} // 0) < $unit;
  }
  return "past cutoff" if ($yard->{work_done} + ($cost->{seconds} || 0)) > $state->{cutoff};
  return;
}

sub plan_all {
  my ($self, $fleet, $counts) = @_;
  my $state = $self->placement_state;
  my %cost;
  my @nowhere;
  for my $type (keys %$fleet) {
    my $entry = $self->type_buildable($type);
    if ($entry) { $cost{$type} = $entry->{cost} || {} }
    else       { push @nowhere, $type }
  }
  for my $type (sort @nowhere) {
    my $need = $fleet->{$type} - $counts->{$type}{have};
    next unless $need > 0;
    $self->{out}->emit("$type: $need unmet; not buildable on any managed yard, nothing planned");
  }
  # Cheap ships claim yard, dock, and store budget before expensive ones.
  my @types = sort {
    ($cost{$a}{seconds} || 0) <=> ($cost{$b}{seconds} || 0) || $a cmp $b
  } grep { defined $cost{$_} } keys %$fleet;
  my @assignments;
  for my $type (@types) {
    my $need = $fleet->{$type} - $counts->{$type}{have};
    next if $need <= 0;
    my ($type_assignments, $unmet) = Yardmaster->plan_builds($state, $type, $need, $cost{$type});
    for my $a (@$type_assignments) {
      push @assignments, {
        %$a,
        type => $type,
        name => $self->{body}{ $a->{body_id} }{name},
        x    => $self->{yard}{ $a->{yard_id} }{x},
        y    => $self->{yard}{ $a->{yard_id} }{y},
      };
    }
    next unless $unmet > 0;
    my @reasons;
    for my $yard (@{ $state->{yards} }) {
      my $reason = Yardmaster->blocking_reason($yard, $state->{bodies}{ $yard->{body_id} },
                                               $type, $cost{$type}, $state);
      next unless defined $reason;
      my $label = $state->{body_names}{ $yard->{body_id} } || $yard->{body_id};
      push @reasons, "$label: $reason";
    }
    my $detail = @reasons ? " (" . join("; ", @reasons) . ")" : "";
    $self->{out}->emit("$type: $unmet unmet, no yard can build now$detail");
  }
  return \@assignments;
}

# --- builds -------------------------------------------------------------------

sub execute_builds {
  my ($self, $assignments) = @_;
  my ($built, $failed) = (0, 0);
  for my $a (@$assignments) {
    next unless $a->{count} > 0;
    my $where = sprintf("yard (%s,%s)", $a->{x} // '?', $a->{y} // '?');
    my $when = $a->{completion} ? ", completing " . Client::format_time($a->{completion}) : "";
    if ($self->{noaction}) {
      $self->{out}->emit("$a->{name}: would build $a->{count} $a->{type} at $where$when");
      next;
    }
    my $count = $a->{count};
    my $ok = eval { $self->{client}->yard_build($a->{yard_id}, $a->{type}, $count); 1 };
    if (my $e = Exception::Class->caught('LacunaRPCException')) {
      if ($count > 1) {
        $ok = eval { $self->{client}->yard_build($a->{yard_id}, $a->{type}, 1); 1 };
        if (my $e2 = Exception::Class->caught('LacunaRPCException')) {
          $failed++;
          $self->{out}->emit("$a->{name}: build of $a->{count} $a->{type} at $where failed: "
                             . $e->text . "; single-ship retry failed: " . $e2->text);
          next;
        }
        die $@ if $@;
        $count = 1;
      }
      else {
        $failed++;
        $self->{out}->emit("$a->{name}: build of 1 $a->{type} at $where failed: " . $e->text);
        next;
      }
    }
    die $@ if $@;
    $built += $count;
    $self->{out}->emit("$a->{name}: built $count $a->{type} at $where$when");
  }
  return ($built, $failed);
}

# --- report -------------------------------------------------------------------

sub summary {
  my ($self, $fleet, $counts, $built, $failed) = @_;
  for my $type (sort keys %$fleet) {
    my $c = $counts->{$type} || { docked => 0, building => 0, have => 0 };
    $self->{out}->emit(sprintf("%-13s %d/%d docked=%d building=%d",
                               $type, $c->{have}, $fleet->{$type},
                               $c->{docked}, $c->{building}));
  }
  $self->{out}->emit(sprintf("Summary: built=%d failed=%d bodies=%d skipped=%d",
                             $built, $failed,
                             scalar keys %{ $self->{body} }, $self->{skipped}));
  return;
}

package Yardmaster::Output;

sub new {
  my ($class, %args) = @_;
  return bless { quiet => $args{quiet} || 0, debug => $args{debug} || 0 }, $class;
}

sub emit {
  my ($self, $message) = @_;
  return if $self->{quiet};
  print Client::format_time(time()) . " yardmaster: $message\n";
  return;
}

sub emit_debug {
  my ($self, $message) = @_;
  return unless $self->{debug};
  print Client::format_time(time()) . " yardmaster: debug: $message\n";
  return;
}

package main;

sub usage {
  print <<"END";
Usage: $0 [options]
  --fleet FILE      Fleet config JSON: ship type -> target count
                    (default yardmaster.json; optional with --ship)
  --ship / -s TYPE=N
                    Target count for a ship type (repeatable;
                    overrides the fleet file)
  --body  / -b PAT  Body name pattern (repeatable; default all bodies)
  --max-build-time T
                    Skip builds that would complete later than now+T
                    (default 2h; T like 45s, 90m, 2h, 1d)
  --config          Client config file (default config.json)
  --noaction / -n   Simulate: plan only, no RPC mutations
  --debug   / -d    Print debug information (repeatable for more)
  --quiet           Suppress routine output; errors still print
  --help            Show this help
END
}

sub main {
  my $config = "config.json";
  my $fleet_file = "yardmaster.json";
  my $max_build_time = "2h";
  my ($noaction, $debug, $quiet, $help) = (0, 0, 0, 0);
  my (@ships, @bodies);
  GetOptions(
    "config=s"         => \$config,
    "fleet=s"          => \$fleet_file,
    "ship|s=s"         => \@ships,
    "body|b=s"         => \@bodies,
    "max-build-time=s" => \$max_build_time,
    "noaction|n"       => \$noaction,
    "debug+"           => \$debug,
    "quiet"            => \$quiet,
    "help"             => \$help,
  ) or die "Try '$0 --help' for usage.\n";
  usage() and exit 0 if $help;
  my $client = Client->new(config => $config);
  my $out = Yardmaster::Output->new(quiet => $quiet, debug => $debug);
  Yardmaster->new(
    client => $client,
    out    => $out,
    args   => {
      fleet_file     => $fleet_file,
      ships          => \@ships,
      bodies         => \@bodies,
      max_build_time => Yardmaster->parse_duration($max_build_time),
      noaction       => $noaction,
    },
  )->run;
  return;
}

main() unless caller;

1;
