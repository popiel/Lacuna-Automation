#!/usr/bin/perl
use strict;
use warnings;

use FindBin;
BEGIN {
  @INC = (@INC, $FindBin::RealBin, "$FindBin::RealBin/local/lib/perl5");
}

use Carp;
use Client;
use DBI;
use Exception::Class;
use File::Path qw(make_path);
use File::Spec;
use Getopt::Long;
use JSON::XS ();
use List::Util qw(first max min sum);
use POSIX qw(strftime);

autoflush STDOUT 1;
autoflush STDERR 1;

our $config_name = "config.json";
our @body_names;
our $debug    = 0;
our $noaction = 0;
our $quiet    = 0;
our $help     = 0;

our $transmute_cap = 0;
our $essentia_floor_override;
our $copies_goal = 9;
our $copies_keep = 6;
our $list_at     = 20;
our $stored_ttl  = 30;
our @exclude_body_names;
our %excluded;
our $missions_dir = "missions";
our $lookback_days = 30;
our $server_mission_dir = "../lacuna_server/mission/missions";
our $server_lib_dir = "../lacuna_server/server/lib";
our %glyph_halls_cache;
our @ore_types;
our @food_types;
our %ships_by_body;
our $prioritized_specs;

our $client;
our $empire_name;
our $essentia_floor = 20;
our %body_name;
our $current_body_name;

our %buildings_for;
our %mc_for;
our %trade_for;
our %transporter_for;
our %ports_for;
our %yards_for;
our %body_coords;
our $sst_body_id;

our $db_file = "stars.db";
our $star_db;
our $star_db_failed = 0;
# The server counts a fleet's arrival on a target for 30 days (the note_arrival
# cache TTL in lacuna_server's Fleet.pm), which is how long a "recently
# probed/scanned" target stays mission-completable without a new send.
our $recent_arrival_window = 30 * 86400;
# Bodies sit at most a couple of units from their star (2 on one axis, 1 on
# the other) and no two stars have overlapping orbits, so the closest stars.db
# row within this squared distance is unambiguous.  Used to pair scanner and
# surveyor sends with an ingest probe for systems stars.db has no bodies for.
our $ingest_probe_star_cutoff = 25;
# The live server rejects spaceport send_ship for trade ships (1009, "Use the
# push feature in the Trade Ministry..."), so relocations go through the Trade
# Ministry: trade ships push themselves with a token cargo (push_items refuses
# an empty hold), and every other ship type rides as cargo, taking up this much
# hold space per ship.
our $ship_cargo_space = 50000;
our %missing_ship_reported;

our $rpc_cap = 100;
# Churning stops before the relist that would follow a list containing a
# mission above the current band: the server lists missions ascending by
# max_university_level, so a mission over the band proves no unskipped
# in-band (LCOT) missions remain behind the visible window.
our $mission_band_max = 10;
# RPCs held back from churning so the fulfill pass can still dispatch
# logistics for the missions already uncovered.
our $churn_budget_floor = 25;
our $fulfill_budget_floor = 5;
our $churn_round_cap = 14;
# Per-run tallies keyed on the result word of each mission's log line
# (skipped, completed, waiting, ...) plus actions for the summary.
our %run_tally;
our %line_emitted;
our %completed_on;
our %vended_objectives;

sub usage {
  print <<"END";
Usage: $0 [--body Name] [options]
  --body   / -b    Colony name (repeatable; default all colonies)
  --config         Client config file (default config.json)
  --noaction / -n  Once: simulate mutations, reads still happen.
                   Twice: fully offline, no RPC at all, report from disk.
  --debug   / -d   Print debug information (repeatable for more)
  --quiet          Suppress routine output; errors still print
  --transmute N    Enable up to N 1:1 transporter transmutations per run
                   (default 0: disabled)
  --essentia-floor Never transmute below this essentia (default auto)
  --goal           LCOT plan copies to accumulate per letter (default 9)
  --keep           LCOT copies retained before selling surplus (default 6)
  --list-at        SST ask price per surplus plan copy (default 20)
  --stored-ttl     Minutes to trust cached stored resources (default 30)
  --db             Star database used to skip sends to recently probed or
                   scanned targets (default stars.db)
  --rpc-cap        Maximum RPC calls per run, login included (default 100)
  --exclude-body / -x
                   Body excluded from all logistics (repeatable); missions
                   vended there are record-only (default: none)
  --help           Show this help
END
}

sub emit {
  return if $quiet;
  my $message = shift;
  my $prefix  = shift // '';
  my @parts = ("missionary");
  push @parts, $current_body_name if defined($current_body_name) && $current_body_name ne '';
  push @parts, $prefix if $prefix ne '';
  print Client::format_time(time()) . " " . join(": ", @parts) . ": $message\n";
}

sub emit_debug {
  return unless $debug;
  my $message = shift;
  my $hash    = shift;
  print Client::format_time(time()) . " $message:\n";
  if (defined $hash) {
    print JSON::XS->new->allow_nonref->canonical->pretty->encode($hash), "\n";
  }
}

sub mission_band_for {
  my $tech_level = shift // 0;
  return 10 if $tech_level <= 0;
  return int(($tech_level - 1) / 10) * 10 + 10;
}

sub rpc_used {
  return ($client && $client->{total_calls}) || 0;
}

sub rpc_remaining {
  return $rpc_cap - rpc_used();
}

sub add_mission_action {
  my ($entry, $token, $count) = @_;
  my $actions = $entry->{action_counts} ||= {};
  $actions->{$token} += $count || 1;
  return;
}

# The single routine-visibility line per mission: planet, title, id, the
# aggregated actions taken this run, and the result.  Guarded so a mission
# id logs at most one line per run no matter how many code paths touch it.
sub mission_line {
  my ($entry, $result, $detail) = @_;
  my $rec = $entry->{rec};
  return if $line_emitted{$rec->{id}}++;
  $run_tally{$result}++;
  my $anchor_id = $entry->{on} && @{$entry->{on}} ? $entry->{on}[0]{body_id} : undef;
  my $planet = defined($anchor_id) ? ($body_name{$anchor_id} || $anchor_id) : '?';
  my @actions;
  my $counts = $entry->{action_counts} || {};
  for my $token (sort keys %$counts) {
    my ($verb, $noun) = split / /, $token, 2;
    $noun //= '';
    $noun .= 's' if $counts->{$token} != 1 && $noun !~ /s\z/;
    push @actions, "$verb " . $counts->{$token} . " $noun";
  }
  my $action_str = @actions ? join(", ", @actions) . " " : "";
  my $detail_str = defined($detail) && length($detail) ? " ($detail)" : "";
  # The planet is part of the message, so suppress emit's body prefix.
  local $current_body_name;
  $current_body_name = undef;
  emit("$planet: $rec->{name} (id $rec->{id}): $action_str-> $result$detail_str");
  return;
}

sub body_label {
  my $id = shift // '';
  return $id unless $id =~ /^\d+\z/;
  return $body_name{$id} || $id;
}

sub parse_args {
  GetOptions(
    "config=s"          => \$config_name,
    "body|b=s"          => \@body_names,
    "debug|d+"          => \$debug,
    "noaction|n+"       => \$noaction,
    "quiet"             => \$quiet,
    "help"              => \$help,
    "transmute=i"       => \$transmute_cap,
    "essentia-floor=i"  => \$essentia_floor_override,
    "goal=i"            => \$copies_goal,
    "keep=i"            => \$copies_keep,
    "list-at=i"         => \$list_at,
    "stored-ttl=i"      => \$stored_ttl,
    "db=s"              => \$db_file,
    "rpc-cap=i"         => \$rpc_cap,
    "exclude-body|x=s"  => \@exclude_body_names,
  ) or die "Try '$0 --help' for usage.\n";
  usage() and exit 0 if $help;
  return;
}

sub sanitize_title {
  my $title = shift // "";
  $title =~ s/[^A-Za-z0-9\-.]/_/g;
  return $title;
}

sub decommify {
  my $number = shift;
  $number =~ s/,//g;
  return $number + 0;
}

sub ship_type_from_display {
  my $display = shift // "";
  my $type = lc($display);
  $type =~ s/\s+/_/g;
  return $type;
}

sub lcot_letter {
  my $class = shift // "";
  return uc($1) if $class =~ /\(([A-I])\)\s*\z/;
  return uc($1) if $class =~ /^LCOT([a-i])\z/i;
  return;
}

sub parse_items {
  my $lines = shift;
  my $items = {
    essentia        => 0,
    happiness       => 0,
    resources       => {},
    glyphs          => {},
    ships           => [],
    fleet_movement  => [],
    plans           => [],
  };
  my %moved;
  for my $line (@{$lines || []}) {
    next unless defined $line;
    (my $work = $line) =~ s/^\s+//;
    $work =~ s/\s+$//;
    next unless length $work;
    my ($count, $rest) = $work =~ /^([\d,]+)\s+(.+)$/ or next;
    $count = decommify($count);

    if ($rest =~ /^essentia\.$/) {
      $items->{essentia} += $count;
    }
    elsif ($rest =~ /^happiness\.$/) {
      $items->{happiness} += $count;
    }
    elsif ($rest =~ /^([a-z_]+) glyphs?$/) {
      $items->{glyphs}{$1} += $count;
    }
    elsif ($rest =~ /^(.+?) \(speed >= ([\d,]+), stealth >= ([\d,]+), hold size >= ([\d,]+), combat >= ([\d,]+), berth >= (\d+)\)$/) {
      push @{$items->{ships}}, {
        type        => ship_type_from_display($1),
        quantity    => $count,
        speed       => decommify($2),
        stealth     => decommify($3),
        hold_size   => decommify($4),
        combat      => decommify($5),
        berth_level => $6 + 0,
      };
    }
    elsif ($rest =~ /^(.+?) \(speed: ([\d,]+), stealth: ([\d,]+), hold size: ([\d,]+), combat: ([\d,]+), berth: (\d+)\)$/) {
      push @{$items->{ships}}, {
        type        => ship_type_from_display($1),
        quantity    => $count,
        speed       => decommify($2),
        stealth     => decommify($3),
        hold_size   => decommify($4),
        combat      => decommify($5),
        berth_level => $6 + 0,
      };
    }
    elsif ($rest =~ /^Send (.+?) to (.+?) \((-?\d+),(-?\d+)\)\.$/) {
      my $movement = {
        ship_type   => ship_type_from_display($1),
        target_name => $2,
        x           => $3 + 0,
        y           => $4 + 0,
      };
      my $key = "$movement->{ship_type}\@$movement->{x},$movement->{y}";
      next if $moved{$key}++;
      push @{$items->{fleet_movement}}, $movement;
    }
    elsif ($rest =~ /^(.+?) \(>= (\d+)(?:\+(\d+))?\) plans?$/) {
      push @{$items->{plans}}, {
        class_name => $1,
        level      => $2 + 0,
        extra      => ($3 // 0) + 0,
        quantity   => $count,
      };
    }
    elsif ($rest =~ /^(.+?) level (\d+)(?:\+(\d+))? plans?$/) {
      push @{$items->{plans}}, {
        class_name => $1,
        level      => $2 + 0,
        extra      => ($3 // 0) + 0,
        quantity   => $count,
      };
    }
    elsif ($rest =~ /^([a-z_]+)$/) {
      $items->{resources}{$1} += $count;
    }
  }
  return $items;
}

sub read_json_file {
  my $path = shift;
  return unless -f $path;
  open(my $fh, '<', $path) or return;
  local $/;
  my $blob = <$fh>;
  close $fh;
  return unless defined $blob && length $blob;
  return eval { JSON::XS->new->decode($blob) };
}

sub write_json_file {
  my ($path, $data) = @_;
  my ($vol, $dir, $file) = File::Spec->splitpath($path);
  make_path($vol ? File::Spec->catpath($vol, $dir, '') : $dir);
  open(my $fh, '>', $path) or die "Can't write $path: $!\n";
  print {$fh} JSON::XS->new->allow_nonref->canonical->pretty->encode($data);
  close $fh;
}

sub mission_payload_keys { qw(id name description objectives rewards max_university_level date_posted) }

sub record_path {
  my ($dir, $mission) = @_;
  return File::Spec->catfile($dir, sanitize_title($mission->{name}), "$mission->{id}.json");
}

sub now_stamp { Client::format_time(time()) }

sub record_instance {
  my ($dir, $mission, $body_id, $building_id) = @_;
  my $path = record_path($dir, $mission);
  my $old  = read_json_file($path) || {};
  my $now  = now_stamp();
  my %payload;
  $payload{$_} = $mission->{$_} for mission_payload_keys();
  my $seen = $old->{seen_on} || {};
  $seen->{$body_id}{$building_id} = $now;
  my %record = (%$old, %payload);
  $record{first_seen}       = $old->{first_seen} || $now;
  $record{first_seen_epoch} = $old->{first_seen_epoch} || time();
  $record{last_seen}        = $now;
  $record{last_seen_epoch}  = time();
  $record{seen_on}          = $seen;
  my $prev_status = $old->{status} || 'active';
  if ($prev_status =~ /^(?:completed|skipped)\z/) {
    $record{status} = $prev_status;
  }
  else {
    $record{status}           = 'active';
    $record{status_evidence}  = 'revend' if $prev_status eq 'no_longer_listed';
  }
  $record{actions}          = $old->{actions} || [];
  write_json_file($path, \%record);
  return \%record;
}

sub all_records {
  my $dir = shift;
  my @records;
  my $title_dir;
  return @records unless -d $dir;
  opendir(my $dh, $dir) or return @records;
  while (my $title = readdir($dh)) {
    next if $title =~ /^\./;
    $title_dir = File::Spec->catfile($dir, $title);
    next unless -d $title_dir;
    opendir(my $th, $title_dir) or next;
    while (my $file = readdir($th)) {
      next unless $file =~ /\.json\z/;
      my $rec = read_json_file(File::Spec->catfile($title_dir, $file));
      push @records, $rec if $rec && $rec->{id};
    }
    closedir $th;
  }
  closedir $dh;
  return @records;
}

sub infer_status_hint {
  my ($record, $records, $now_epoch) = @_;
  my $age = $now_epoch - ($record->{first_seen_epoch} || $now_epoch);
  return 'likely_72h_expiry' if $record->{first_seen_epoch} && $age > 72 * 3600;
  for my $rec (@{$records || []}) {
    next unless $rec->{name} eq $record->{name};
    next unless ($rec->{status} || '') eq 'completed';
    return 'title_completed_by_us_recently';
  }
  return 'likely_sniped';
}

sub retire_missing_instances {
  my ($records, $fresh_ids_by_building, $now_epoch) = @_;
  my @retired;
  for my $record (@$records) {
    next unless ($record->{status} || 'active') eq 'active';
    my $seen = $record->{seen_on} || {};
    my @buildings = map { keys %$_ } values %$seen;
    next unless @buildings;
    my ($evidence, $missing) = (0, 0);
    for my $building_id (@buildings) {
      my $fresh = $fresh_ids_by_building->{$building_id};
      next unless $fresh;
      $evidence++;
      $missing++ unless grep { $_ == $record->{id} } @$fresh;
    }
    next unless $evidence && $missing == $evidence;
    $record->{status}          = 'no_longer_listed';
    $record->{status_at}       = now_stamp();
    $record->{status_evidence} = "list_diff:all_vending_buildings";
    $record->{status_hint}     = infer_status_hint($record, $records, $now_epoch);
    push @retired, $record;
  }
  return @retired;
}

sub union_needed {
  my @parsed = @_;
  my $needed = {
    essentia  => 0,
    happiness => 0,
    resources => {},
    glyphs    => {},
    ships     => [],
    plans     => [],
  };
  for my $items (@parsed) {
    next unless $items;
    $needed->{essentia}  = max($needed->{essentia},  $items->{essentia}  || 0);
    $needed->{happiness} = max($needed->{happiness}, $items->{happiness} || 0);
    $needed->{resources}{$_} += $items->{resources}{$_} for keys %{$items->{resources} || {}};
    $needed->{glyphs}{$_}    += $items->{glyphs}{$_}    for keys %{$items->{glyphs}    || {}};
    push @{$needed->{ships}}, @{$items->{ships} || []};
    push @{$needed->{plans}}, @{$items->{plans} || []};
  }
  return $needed;
}

sub ship_meets_spec {
  my ($ship, $spec) = @_;
  return 0 unless ($ship->{type} || '') eq ($spec->{type} || '');
  return 0 unless ($ship->{speed}       || 0) >= ($spec->{speed}       || 0);
  return 0 unless ($ship->{stealth}     || 0) >= ($spec->{stealth}     || 0);
  return 0 unless ($ship->{hold_size}   || 0) >= ($spec->{hold_size}   || 0);
  return 0 unless ($ship->{combat}      || 0) >= ($spec->{combat}      || 0);
  return 0 unless ($ship->{berth_level} || 0) >= ($spec->{berth_level} || 0);
  return 1;
}

sub plan_class_key {
  my $name = shift // '';
  $name =~ s/.*:://;
  $name = lc($name);
  $name =~ s/[^a-z0-9]//g;
  return $name;
}

sub plan_meets_spec {
  my ($plan, $spec) = @_;
  return 0 unless plan_class_key($plan->{class_name}) eq plan_class_key($spec->{class_name});
  return 0 unless ($plan->{level} || 0) >= ($spec->{level} || 0);
  return 0 unless ($plan->{extra} || 0) >= ($spec->{extra} || 0);
  return 1;
}

sub classify_rewards {
  my ($rewards, $needed) = @_;
  for my $plan (@{$rewards->{plans} || []}) {
    my $letter = lcot_letter($plan->{class_name});
    return (lcot => $letter, "LCOT plan $letter") if $letter;
  }
  return (useful => undef, 'happiness') if $needed->{happiness} && $rewards->{happiness};
  return (useful => undef, 'essentia')  if $needed->{essentia}  && $rewards->{essentia};
  for my $resource (keys %{$rewards->{resources} || {}}) {
    return (useful => undef, "resource $resource") if $needed->{resources}{$resource};
  }
  for my $glyph (keys %{$rewards->{glyphs} || {}}) {
    return (useful => undef, "glyph $glyph") if $needed->{glyphs}{$glyph};
  }
  for my $ship (@{$rewards->{ships} || []}) {
    for my $spec (@{$needed->{ships} || []}) {
      return (useful => undef, "ship $ship->{type}") if ship_meets_spec($ship, $spec);
    }
  }
  for my $plan (@{$rewards->{plans} || []}) {
    for my $spec (@{$needed->{plans} || []}) {
      return (useful => undef, "plan $plan->{class_name}") if plan_meets_spec($plan, $spec);
    }
  }
  return (useless => undef, 'nothing in the needed set');
}

sub should_skip {
  my ($class, $rewards, $objectives, $context) = @_;
  return 0 unless $class eq 'useless';
  $context ||= {};
  return 1 if trade_useless($rewards, $objectives, $context);
  return 1 if ship_trade_useless($rewards, $objectives, $context);
  my $valuable = @{$rewards->{plans} || []} || @{$rewards->{ships} || []}
              || %{$rewards->{glyphs} || {}} || $rewards->{essentia} || $rewards->{happiness};
  return 0 if $valuable;
  my $rew_res = sum(values %{$rewards->{resources} || {}});
  my $obj_res = sum(values %{$objectives->{resources} || {}});
  return 1 if !$rew_res;
  return 1 if $rew_res <= $obj_res;
  return 1 if ($objectives->{essentia} || 0) > ($rewards->{essentia} || 0);
  return 0;
}

sub lcot_holdings_from_plans {
  my ($plan_lists) = @_;
  my %holdings;
  for my $key (keys %{$plan_lists || {}}) {
    my $entry  = $plan_lists->{$key};
    my $plans  = ref($entry) eq 'ARRAY' ? $entry : ($entry->{plans} || []);
    for my $plan (@$plans) {
      next unless ($plan->{plan_type} || '') =~ /^LCOT([a-i])\z/i;
      $holdings{uc($1)} += ($plan->{quantity} || 0);
    }
  }
  return \%holdings;
}

sub add_listed_holdings {
  my ($holdings, $offer_items) = @_;
  for my $plan (@{$offer_items || []}) {
    my $letter = lcot_letter($plan->{class_name});
    next unless $letter;
    $holdings->{$letter} += ($plan->{quantity} || 0);
  }
  return $holdings;
}

sub sellable_copies {
  my ($holdings, $listed, $keep) = @_;
  my %sellable;
  for my $letter (keys %$holdings) {
    my $copies = $holdings->{$letter} - ($listed->{$letter} || 0);
    my $excess = $copies - $keep;
    $sellable{$letter} = $excess if $excess > 0;
  }
  return \%sellable;
}

sub outstanding_letters {
  my ($holdings, $goal) = @_;
  return grep { ($holdings->{$_} || 0) < $goal } 'A' .. 'I';
}

sub compute_essentia_floor {
  my ($needed, $base) = @_;
  return max($base || 20, ($needed->{essentia} || 0) + 10);
}

sub spec_key {
  my $spec = shift;
  return sprintf("%s#%05d#%05d#%05d#%05d",
                 $spec->{type},
                 $spec->{combat}    || 0,
                 $spec->{speed}     || 0,
                 $spec->{stealth}   || 0,
                 $spec->{hold_size} || 0);
}

sub merge_specs {
  my $specs = shift;
  my %merged;
  for my $spec (@{$specs || []}) {
    my $key = spec_key($spec);
    if ($merged{$key}) {
      $merged{$key}{quantity} += $spec->{quantity} || 1;
    }
    else {
      my %copy = %$spec;
      $copy{quantity} ||= 1;
      $merged{$key} = \%copy;
    }
  }
  return [values %merged];
}

sub stat_order_key {
  my $ship = shift;
  return sprintf("%07d%06d%05d%04d%02d",
                 $ship->{hold_size}   || 0,
                 $ship->{speed}       || 0,
                 $ship->{stealth}     || 0,
                 $ship->{combat}      || 0,
                 $ship->{berth_level} || 0);
}

sub ship_name_order {
  return lc($a->{name} // '') cmp lc($b->{name} // '')
      || ($a->{id} || 0) <=> ($b->{id} || 0);
}

sub ship_stat_order {
  return stat_order_key($a) cmp stat_order_key($b)
      || ($a->{id} || 0) <=> ($b->{id} || 0);
}

sub mirror_consume {
  my ($ships, $specs, $order) = @_;
  my $merged = merge_specs($specs);
  my $total_needed = sum(map { $_->{quantity} } @$merged);
  my %by_key;
  my $pass = 1;
  my @messages;
  for my $spec (@$merged) {
    my @candidates = grep {
      ship_meets_spec($_, $spec) && (($_->{task} || 'Docked') eq 'Docked')
    } @$ships;
    my $cmp = $order eq 'stats' ? \&ship_stat_order : \&ship_name_order;
    @candidates = sort $cmp @candidates;
    splice(@candidates, $total_needed) if @candidates > $total_needed;
    if (@candidates < $spec->{quantity}) {
      $pass = 0;
      push @messages, sprintf("Need %d of %s (speed >= %s, stealth >= %s, hold size >= %s, combat >= %s, berth >= %s)",
                              $spec->{quantity}, $spec->{type},
                              $spec->{speed} || 0, $spec->{stealth} || 0,
                              $spec->{hold_size} || 0, $spec->{combat} || 0,
                              $spec->{berth_level} || 0);
    }
    $by_key{spec_key($spec)} = {
      spec        => $spec,
      candidates  => \@candidates,
      total_found => scalar @candidates,
    };
  }
  my @id_list;
  if ($pass) {
    my %pending = %by_key;
    while (%pending) {
      my ($key) = sort {
        ($pending{$a}{total_found} - $pending{$a}{spec}{quantity})
        <=>
        ($pending{$b}{total_found} - $pending{$b}{spec}{quantity})
        || $a cmp $b
      } keys %pending;
      my $entry = $pending{$key};
      my @taken;
      for my $ship (@{$entry->{candidates}}) {
        last if scalar @taken >= $entry->{spec}{quantity};
        next if grep { $_ == ($ship->{id} || 0) } @id_list;
        push @taken, $ship->{id};
      }
      push @id_list, @taken;
      delete $pending{$key};
      for my $lkey (keys %pending) {
        $pending{$lkey}{candidates} = [ grep {
          my $id = $_->{id} || 0;
          !grep { $_ == $id } @taken;
        } @{$pending{$lkey}{candidates}} ];
        $pending{$lkey}{total_found} = scalar @{$pending{$lkey}{candidates}};
      }
    }
    if ($total_needed > scalar @id_list) {
      $pass = 0;
      push @messages, "Total qualifying ships, came up short.";
    }
  }
  return { pass => $pass, messages => \@messages, ids => \@id_list };
}

sub scheme_name {
  my ($prefix, $ship) = @_;
  return sprintf("%s h%07d s%06d t%05d c%04d b%02d",
                 $prefix,
                 $ship->{hold_size}   || 0,
                 $ship->{speed}       || 0,
                 $ship->{stealth}     || 0,
                 $ship->{combat}      || 0,
                 $ship->{berth_level} || 0);
}

sub is_scheme_name {
  my $name = shift // '';
  return $name =~ /\A(?:zz|aa)m h\d{7} s\d{6} t\d{5} c\d{4} b\d{2}\z/ ? 1 : 0;
}

sub simulate_rename_plan {
  my ($ships, $specs, $mode) = @_;
  my $prefix = $mode eq 'keep' ? 'zzm' : 'aam';
  my $desired = mirror_consume($ships, $specs, 'stats');
  return { feasible => 0, renames => {} } unless $desired->{pass};
  my @desired_ids = @{$desired->{ids}};
  my %renames;
  my @working = map { { %{$_} } } @$ships;
  my $guard = scalar(@working) + 1;
  while ($guard-- > 0) {
    for my $ship (@working) {
      $ship->{name} = $renames{$ship->{id}} if exists $renames{$ship->{id}};
    }
    my $would = mirror_consume(\@working, $specs, 'name');
    my @consumed_undesired = grep { my $id = $_; !grep { $_ == $id } @desired_ids } @{$would->{ids}};
    my @desired_missed     = grep { my $id = $_; !grep { $_ == $id } @{$would->{ids}} } @desired_ids;
    my @primary   = $mode eq 'keep' ? @consumed_undesired : @desired_missed;
    my @secondary = $mode eq 'keep' ? @desired_missed     : @consumed_undesired;
    return { feasible => 1, renames => \%renames, ids => $would->{ids} }
      unless @primary || @secondary;
    my $progress = rename_stragglers(\@primary, \%renames, \@working, $prefix);
    $progress = rename_stragglers(\@secondary, \%renames, \@working, $prefix) unless $progress;
    last unless $progress;
  }
  return { feasible => 0, renames => \%renames };
}

sub rename_stragglers {
  my ($ids, $renames, $working, $prefix) = @_;
  my $progress = 0;
  for my $id (@$ids) {
    next if exists $renames->{$id};
    my ($ship) = grep { ($_->{id} || 0) == $id } @$working;
    next unless $ship;
    my $new = scheme_name($prefix, $ship);
    next if ($ship->{name} // '') eq $new;
    $renames->{$id} = $new;
    $progress++;
  }
  return $progress;
}

sub choose_rename_plan {
  my ($ships, $specs) = @_;
  my $would = mirror_consume($ships, $specs, 'name');
  return { needed => 0, mode => '', renames => {} } unless $would->{pass};
  my $desired = mirror_consume($ships, $specs, 'stats');
  return { needed => 0, mode => '', renames => {} } unless $desired->{pass};
  my %want = map { $_ => 1 } @{$desired->{ids}};
  return { needed => 0, mode => '', renames => {} } unless grep { !$want{$_} } @{$would->{ids}};
  my $keep    = simulate_rename_plan($ships, $specs, 'keep');
  my $consume = simulate_rename_plan($ships, $specs, 'consume');
  my $keep_n    = $keep->{feasible}    ? scalar keys %{$keep->{renames}}    : undef;
  my $consume_n = $consume->{feasible} ? scalar keys %{$consume->{renames}} : undef;
  return { needed => 0, mode => '', renames => {}, blocked => 1 }
    unless defined $keep_n || defined $consume_n;
  if (defined $keep_n && (!defined $consume_n || $keep_n <= $consume_n)) {
    return { needed => $keep_n, mode => 'keep', renames => $keep->{renames}, plan => $keep };
  }
  return { needed => $consume_n, mode => 'consume', renames => $consume->{renames}, plan => $consume };
}

sub online_run {
  my $status = eval { connect_client() };
  if (my $e = Exception::Class->caught('LacunaRPCException')) {
    emit("$e", "rpc error");
    return;
  }
  die $@ if $@;
  my @body_ids = resolve_bodies($status);
  return unless @body_ids;
  resolve_exclusions();

  my @mcs = locate_mission_commands(\@body_ids);
  emit("no Mission Command on any body; nothing to do"), return unless @mcs;

  %run_tally = ();
  %line_emitted = ();
  %vended_objectives = ();
  %completed_on = ();
  $mission_band_max = mission_band_for($status->{tech_level});
  emit_debug("mission band max $mission_band_max (tech level "
             . (defined $status->{tech_level} ? $status->{tech_level} : '?') . ")");

  %ships_by_body = map { $_ => body_ships($_) } @body_ids;
  sync_and_report_arrivals(\@body_ids);

  my %plan_lists = fetch_plan_lists(\@body_ids);
  my $holdings   = lcot_holdings_from_plans(\%plan_lists);
  my ($listed, $trades_active) = sst_listed_copies();
  add_listed_holdings($holdings, $listed);
  my @outstanding = outstanding_letters($holdings, $copies_goal);
  emit_debug("LCOT holdings", $holdings);

  my $needed = needed_set_from_records();
  $essentia_floor = compute_essentia_floor($needed, $essentia_floor_override || 20);

  my $prioritized = prioritized_objectives({});
  $prioritized_specs = $prioritized->{ships};
  my $rates = empire_resource_rates(\@body_ids);
  my @yard_ids = map { @{$_ || []} } values %yards_for;
  my $context = {
    prioritized_consumed   => $prioritized->{resources},
    prioritized_ship_specs => $prioritized->{ships},
    rates                  => $rates,
    yard_buildable         => yard_buildable_data(\@yard_ids, $rates),
  };

  my ($vended, $fresh_by_building)
    = churn_missions(\@mcs, $needed, $prioritized, $context, \@outstanding);
  retire_from_lists($vended, $fresh_by_building);
  classify_and_fulfill($vended, $needed, $context, \@outstanding, \%plan_lists);

  if (%completed_on && !$noaction && rpc_remaining() >= $churn_budget_floor) {
    my @completed_mcs = grep { $completed_on{$_->{body_id}} } @mcs;
    my ($vended_more, $fresh_more)
      = churn_missions(\@completed_mcs, $needed, $prioritized, $context, \@outstanding);
    @$vended{keys %$vended_more} = values %$vended_more;
    $fresh_by_building->{$_} = $fresh_more->{$_} for keys %$fresh_more;
    classify_and_fulfill($vended, $needed, $context, \@outstanding, \%plan_lists);
  }

  emit_leftover_lines($vended);
  sst_sales($holdings, $listed, $trades_active, \%plan_lists) if $sst_body_id;
  summary($holdings);
  return;
}

sub classify_and_fulfill {
  my ($vended, $needed, $context, $outstanding, $plan_lists) = @_;
  my @work = classify_vended($vended, $needed, $outstanding, $context);
  refresh_classifications($needed, $outstanding, $context);
  my @todo = grep { ($_->{class} eq 'lcot' || $_->{class} eq 'useful')
                    && ($_->{rec}{status} || 'active') eq 'active'
                    && !$line_emitted{$_->{rec}{id}} } @work;
  @todo = sort { $a->{rec}{priority} <=> $b->{rec}{priority} } @todo;
  fulfill_missions(\@todo, $plan_lists);
  return;
}

sub connect_client {
  $client = Client->new(config => $config_name, rpc_budget => $rpc_cap);
  my $status = $client->empire_status;
  $empire_name = $status->{name};
  return $status;
}

sub resolve_bodies {
  my $status = shift;
  my $planets = $status->{planets} || {};
  my @ids;
  if (@body_names) {
    for my $name (@body_names) {
      my $id = eval { $client->match_planet($name) };
      if (my $e = Exception::Class->caught('LacunaRPCException')) {
        emit("$name: " . $e->error, "body");
        next;
      }
      die $@ if $@;
      push @ids, $id;
    }
  }
  else {
    @ids = sort keys %$planets;
  }
  emit("no usable bodies"), return () unless @ids;
  %body_name = %$planets;
  $current_body_name = undef;
  my %id_by_name = reverse %$planets;
  for my $colony (@{$status->{bodies}{colonies} || []}) {
    next unless defined($colony->{x}) && defined($colony->{y});
    next unless ($colony->{empire_id} || '') eq ($status->{id} || '');
    my $id = $id_by_name{$colony->{name}};
    $body_coords{$id} = [$colony->{x}, $colony->{y}] if $id;
  }
  return @ids;
}

sub locate_mission_commands {
  my $body_ids = shift;
  my @mcs;
  for my $body_id (@$body_ids) {
    $current_body_name = $body_name{$body_id} || $body_id;
    my $buildings = eval { $client->body_buildings($body_id) };
    if (my $e = Exception::Class->caught('LacunaRPCException')) {
      emit(body_label($body_id) . ": " . $e->error, "buildings");
      next;
    }
    die $@ if $@;
    next unless $buildings;
    my @mc = $client->find_building($body_id, "Mission Command");
    unless (@mc) {
      emit(body_label($body_id) . " has no Mission Command");
      next;
    }
    my ($trade) = $client->find_building($body_id, "Trade Ministry");
    my ($transporter) = $client->find_building($body_id, "Subspace Transporter");
    my @ports = $client->find_building($body_id, "Space Port");
    my @yards = $client->find_building($body_id, "Shipyard");
    push @mcs, {
      body_id => $body_id, building_id => $mc[0]{id}, level => $mc[0]{level},
    };
    $trade_for{$body_id}       = $trade->{id}       if $trade;
    $transporter_for{$body_id} = $transporter->{id} if $transporter;
    $ports_for{$body_id}       = [ map { $_->{level} } @ports ];
    $yards_for{$body_id}       = [ map { $_->{id} } @yards ];
    $sst_body_id = $body_id if $transporter;
  }
  return @mcs;
}

sub union_needed_into {
  my ($needed, $items) = @_;
  return unless $items;
  $needed->{essentia}  = max($needed->{essentia}  || 0, $items->{essentia}  || 0);
  $needed->{happiness} = max($needed->{happiness} || 0, $items->{happiness} || 0);
  $needed->{resources}{$_} += ($items->{resources}{$_} || 0)
    for keys %{$items->{resources} || {}};
  $needed->{glyphs}{$_} += ($items->{glyphs}{$_} || 0)
    for keys %{$items->{glyphs} || {}};
  push @{$needed->{ships}},  @{$items->{ships} || []};
  push @{$needed->{plans}}, @{$items->{plans} || []};
  return;
}

sub union_prioritized_into {
  my ($prioritized, $objectives) = @_;
  $prioritized->{resources}{$_} = 1 for keys %{$objectives->{resources} || {}};
  for my $spec (@{$objectives->{ships} || []}) {
    push @{$prioritized->{ships}{$spec->{type}}}, $spec;
  }
  return;
}

sub mission_prioritized {
  my $rewards = shift;
  return 1 if grep { lcot_letter($_->{class_name}) } @{$rewards->{plans} || []};
  return 1 if rewards_glyph_halls($rewards);
  return 0;
}

# Per Mission Command: list the visible missions, record them, skip the
# skippable junk, and re-list.  The loop ends when every visible slot holds a
# mission worth keeping (nothing was skippable), when a mission above the
# current band is visible (it prevents the next relist: the server lists
# ascending by max_university_level, so nothing in-band can remain hidden),
# or when the RPC budget needs conserving.
sub churn_missions {
  my ($mcs, $needed, $prioritized, $context, $outstanding) = @_;
  my %vended;
  my %fresh_by_building;
  my %outstanding = map { $_ => 1 } @{$outstanding || []};
  # Skips are server-global for 30 days, so each mission id is skipped at most
  # once per run no matter how many Mission Commands list it.
  my %handled;
  for my $mc (@$mcs) {
    $current_body_name = $body_name{$mc->{body_id}} || $mc->{body_id};
    my $budget_stop = 0;
    my $round = 0;
    while ($round++ < $churn_round_cap && !$budget_stop) {
      my $list = eval { $client->mission_list($mc->{building_id}) };
      if (my $e = Exception::Class->caught('LacunaRPCException')) {
        emit("mission list $mc->{building_id}: " . $e->error, "vend");
        last;
      }
      if (my $e = Exception::Class->caught('LacunaRPCBudgetException')) {
        $budget_stop = 1;
        last;
      }
      die $@ if $@;
      my @missions = $list && $list->{missions} ? @{$list->{missions}} : ();
      last unless @missions;
      $fresh_by_building{$mc->{building_id}} = [ map { $_->{id} } @missions ];
      emit_debug("mc $mc->{building_id} round $round lists " . scalar(@missions));
      my ($saw_over_band, @skippable) = (0);
      for my $mission (@missions) {
        if ($handled{$mission->{id}}) {
          # Already skipped this run; a stale list (or a frozen test client)
          # may still show it, but it must not rejoin the work set.
          delete $vended{$mission->{id}};
          next;
        }
        my $entry = $vended{$mission->{id}} ||= { mission => $mission, on => [] };
        unless (grep { $_->{building_id} == $mc->{building_id} } @{$entry->{on}}) {
          push @{$entry->{on}},
            { body_id => $mc->{body_id}, building_id => $mc->{building_id} };
        }
        $entry->{rec} = record_instance($missions_dir, $mission, $mc->{body_id}, $mc->{building_id});
        $saw_over_band = 1 if ($mission->{max_university_level} || 0) > $mission_band_max;
        my $rewards    = parse_items($mission->{rewards});
        my $objectives = parse_items($mission->{objectives});
        if (mission_prioritized($rewards) && !$vended_objectives{$mission->{id}}) {
          $vended_objectives{$mission->{id}} = 1;
          union_needed_into($needed, $objectives);
          union_prioritized_into($prioritized, $objectives);
        }
        my ($class, $priority, $reason, $letter)
          = classification_for($rewards, $objectives, $needed, \%outstanding, $context);
        my $rec = $entry->{rec};
        $rec->{classification}        = $class;
        $rec->{priority}              = $priority;
        $rec->{classification_reason} = $reason;
        $rec->{lcot_letter}           = $letter if defined $letter;
        $entry->{class} = $class;
        if ($class eq 'useless' && !$handled{$mission->{id}}
            && should_skip('useless', $rewards, $objectives, $context)) {
          push @skippable, $entry;
        }
      }
      my $skipped_any = 0;
      for my $entry (@skippable) {
        my $mission = $entry->{mission};
        last if $budget_stop;
        if ($noaction) {
          record_action($entry->{rec}, { action => 'skip', result => 'simulated' });
          $handled{$mission->{id}} = 1;
          mission_line($entry, 'skipped');
          $skipped_any = 1;
          delete $vended{$mission->{id}};
          next;
        }
        last if rpc_remaining() <= $fulfill_budget_floor;
        my $ok = eval { $client->mission_skip($mc->{building_id}, $mission->{id}); 1 };
        if (my $e = Exception::Class->caught('LacunaRPCException')) {
          emit("skip $mission->{id}: " . $e->error, "skip");
          record_action($entry->{rec}, { action => 'skip', result => 'error: ' . $e->error });
          $handled{$mission->{id}} = 1;
          next;
        }
        if (my $e = Exception::Class->caught('LacunaRPCBudgetException')) {
          $budget_stop = 1;
          last;
        }
        die $@ if $@;
        my $rec = $entry->{rec};
        $rec->{status}          = 'skipped';
        $rec->{status_at}       = now_stamp();
        $rec->{status_evidence} = 'rpc:skip_mission';
        record_action($rec, { action => 'skip', result => 'ok' });
        write_json_file(record_path($missions_dir, $rec), $rec);
        $handled{$mission->{id}} = 1;
        mission_line($entry, 'skipped');
        $skipped_any = 1;
        delete $vended{$mission->{id}};
      }
      last if $budget_stop;
      last if $noaction;
      last if $saw_over_band;
      last unless $skipped_any;
      last if rpc_remaining() < $churn_budget_floor;
    }
  }
  $current_body_name = undef;
  return (\%vended, \%fresh_by_building);
}

sub emit_leftover_lines {
  my $vended = shift;
  for my $id (sort keys %$vended) {
    my $entry = $vended->{$id};
    next if $line_emitted{$id};
    mission_line($entry, 'kept');
  }
  return;
}

sub retire_from_lists {
  my ($vended, $fresh_by_building) = @_;
  my @records = all_records($missions_dir);
  my @retired = retire_missing_instances(\@records, $fresh_by_building, time());
  $current_body_name = undef;
  for my $rec (@retired) {
    write_json_file(record_path($missions_dir, $rec), $rec);
    emit_debug("retired from lists: $rec->{name} (id $rec->{id}) [$rec->{status_hint}]");
  }
  return;
}

sub fetch_plan_lists {
  my $body_ids = shift;
  my %plan_lists;
  for my $body_id (@$body_ids) {
    my $plans = eval { $client->body_plans($body_id) };
    if (my $e = Exception::Class->caught('LacunaRPCException')) {
      emit_debug("plan fetch failed for $body_id: " . $e->error);
      next;
    }
    die $@ if $@;
    $plan_lists{$body_id} = $plans if $plans;
  }
  return %plan_lists;
}

sub sst_listed_copies {
  return ([], 0) unless $sst_body_id && $transporter_for{$sst_body_id};
  my $market = eval {
    $client->call(transporter => view_my_market => $transporter_for{$sst_body_id}, 1)
  };
  if (my $e = Exception::Class->caught('LacunaRPCException')) {
    emit("view_my_market: " . $e->error, "sst");
    return ([], 0);
  }
  die $@ if $@;
  my @listed;
  my $trades = $market->{trades} || [];
  for my $trade (@$trades) {
    my $items = parse_items([$trade->{offer}]);
    push @listed, @{$items->{plans}};
  }
  return (\@listed, scalar @$trades);
}

sub read_mission_file {
  my $path = shift;
  open(my $fh, '<', $path) or return;
  my @lines;
  while (my $line = <$fh>) {
    next if $line =~ /^\s*#/;
    push @lines, $line;
  }
  close $fh;
  return eval { JSON::XS->new->decode(join('', @lines)) };
}

sub file_rewards_lcot {
  my $data = shift;
  return 0 unless $data && $data->{mission_reward} && $data->{mission_reward}{plans};
  for my $plan (@{$data->{mission_reward}{plans}}) {
    return 1 if ($plan->{classname} || '') =~ /Building::LCOT[a-i]\z/i;
  }
  return 0;
}

sub lcot_objectives_from_file {
  my $data = shift;
  my $obj  = ($data || {})->{mission_objective} || {};
  my $items = {
    essentia  => ($obj->{essentia}  || 0) + 0,
    happiness => ($obj->{happiness} || 0) + 0,
    resources => {},
    glyphs    => {},
    ships     => [],
    plans     => [],
  };
  for my $resource (keys %{$obj->{resources} || {}}) {
    $items->{resources}{$resource} = ($obj->{resources}{$resource} || 0) + 0;
  }
  for my $glyph (@{$obj->{glyphs} || []}) {
    $items->{glyphs}{$glyph->{type}} = ($glyph->{quantity} || 0) + 0;
  }
  for my $ship (@{$obj->{ships} || []}) {
    push @{$items->{ships}}, {
      type        => $ship->{type},
      quantity    => ($ship->{quantity} || 1) + 0,
      speed       => ($ship->{speed} || 0) + 0,
      stealth     => ($ship->{stealth} || 0) + 0,
      hold_size   => ($ship->{hold_size} || 0) + 0,
      combat      => ($ship->{combat} || 0) + 0,
      berth_level => ($ship->{berth_level} || 0) + 0,
    };
  }
  for my $plan (@{$obj->{plans} || []}) {
    push @{$items->{plans}}, {
      class_name => $plan->{classname},
      level      => ($plan->{level} || 0) + 0,
      extra      => ($plan->{extra_build_level} || 0) + 0,
      quantity   => ($plan->{quantity} || 1) + 0,
    };
  }
  return $items;
}

sub mission_files {
  return () unless -d $server_mission_dir;
  return (sort glob(File::Spec->catfile($server_mission_dir, '*.mission')),
          sort grep { !/\.mission\z/ } glob(File::Spec->catfile($server_mission_dir, '*.part*')));
}

sub lcot_objectives_from_files {
  my @parsed;
  for my $file (mission_files()) {
    my $data = read_mission_file($file) or next;
    next unless file_rewards_lcot($data);
    push @parsed, lcot_objectives_from_file($data);
  }
  return @parsed;
}

sub load_resource_types {
  return if @ore_types && @food_types;
  my $constants = File::Spec->catfile($server_lib_dir, 'Lacuna', 'Constants.pm');
  return unless -f $constants;
  open(my $fh, '<', $constants) or return;
  while (my $line = <$fh>) {
    if ($line =~ /use constant FOOD_TYPES => \(qw\(([^)]*)\)\)/) {
      @food_types = split ' ', $1;
    }
    elsif ($line =~ /use constant ORE_TYPES => \(qw\(([^)]*)\)\)/) {
      @ore_types = split ' ', $1;
    }
  }
  close $fh;
  return;
}

sub resource_category {
  my $resource = shift;
  load_resource_types();
  return 'water'  if $resource eq 'water';
  return 'energy' if $resource eq 'energy';
  return 'waste'  if $resource eq 'waste';
  return 'ore'    if grep { $_ eq $resource } @ore_types;
  return 'food'   if grep { $_ eq $resource } @food_types;
  return;
}

sub empire_resource_rates {
  my $body_ids = shift;
  my %rates = map { $_ => 0 } qw(water energy waste ore food);
  for my $body_id (@$body_ids) {
    my $status = $client->estimated_body_status($body_id);
    $status = eval { $client->body_status($body_id) } unless $status;
    if (my $e = Exception::Class->caught('LacunaRPCException')) {
      emit_debug("body status unavailable for $body_id: " . $e->error);
      next;
    }
    die $@ if $@;
    next unless $status;
    $rates{water}  += $status->{water_hour}  || 0;
    $rates{energy} += $status->{energy_hour} || 0;
    $rates{waste}  += $status->{waste_hour}  || 0;
    $rates{ore}    += $status->{ore_hour}    || 0;
    $rates{food}   += $status->{food_hour}   || 0;
  }
  return \%rates;
}

sub trade_useless {
  my ($rewards, $objectives, $context) = @_;
  my $wanted = $context->{prioritized_consumed} or return;
  my $rates  = $context->{rates} or return;
  return unless %{$objectives->{resources} || {}};
  my @reward_res = keys %{$rewards->{resources} || {}};
  return unless @reward_res;
  return if @{$rewards->{plans} || []} || @{$rewards->{ships} || []}
         || %{$rewards->{glyphs} || {}} || $rewards->{essentia} || $rewards->{happiness};
  for my $res (keys %{$objectives->{resources}}) {
    next unless $wanted->{$res};
    my $cat = resource_category($res) or next;
    my $consumed_rate = $rates->{$cat} // 0;
    for my $reward_res (@reward_res) {
      my $rcat = resource_category($reward_res) or next;
      my $reward_rate = $rates->{$rcat} // 0;
      return "consumes needed $res ($cat at $consumed_rate/h) for $reward_res ($rcat at $reward_rate/h)"
        if $reward_rate > $consumed_rate;
    }
  }
  return;
}

sub mission_file_rewards_glyph_halls {
  my $data = shift;
  my %keys = glyph_halls_plan_keys();
  my $plans = ($data->{mission_reward} || {})->{plans} or return 0;
  for my $plan (@$plans) {
    return 1 if $keys{plan_class_key($plan->{classname})};
  }
  return 0;
}

sub file_ship_specs {
  my $obj = shift;
  my @specs;
  for my $ship (@{$obj->{ships} || []}) {
    push @specs, {
      type        => $ship->{type},
      quantity    => ($ship->{quantity} || 1) + 0,
      speed       => ($ship->{speed} || 0) + 0,
      stealth     => ($ship->{stealth} || 0) + 0,
      hold_size   => ($ship->{hold_size} || 0) + 0,
      combat      => ($ship->{combat} || 0) + 0,
      berth_level => ($ship->{berth_level} || 0) + 0,
    };
  }
  return @specs;
}

sub prioritized_objectives {
  my $vended = shift;
  my (%consumed, %specs);
  for my $file (mission_files()) {
    my $data = read_mission_file($file) or next;
    next unless file_rewards_lcot($data) || mission_file_rewards_glyph_halls($data);
    my $obj = $data->{mission_objective} || {};
    $consumed{$_} = 1 for keys %{$obj->{resources} || {}};
    push @{$specs{$_->{type}}}, $_ for file_ship_specs($obj);
  }
  for my $entry (values %{$vended || {}}) {
    my $rewards = parse_items($entry->{mission}{rewards});
    next unless (grep { lcot_letter($_->{class_name}) } @{$rewards->{plans}})
             || rewards_glyph_halls($rewards);
    my $objectives = parse_items($entry->{mission}{objectives});
    $consumed{$_} = 1 for keys %{$objectives->{resources} || {}};
    push @{$specs{$_->{type}}}, $_ for @{$objectives->{ships} || []};
  }
  return { resources => \%consumed, ships => \%specs };
}

sub prioritized_consumed_resources {
  return prioritized_objectives($_[0])->{resources};
}

sub prioritized_ship_specs {
  return prioritized_objectives($_[0])->{ships};
}

sub accumulation_time {
  my ($resources, $rates, $missing_rate) = @_;
  my $total = 0;
  for my $res (keys %{$resources || {}}) {
    my $cat = resource_category($res);
    if (!defined $cat && grep { $res eq $_ } qw(water energy waste ore food)) {
      $cat = $res;
    }
    next unless defined $cat;
    my $rate = $rates->{$cat} || 0;
    if ($rate <= 0) {
      return 9e9 if ($missing_rate // 'inf') eq 'inf';
      next;
    }
    $total += $resources->{$res} / $rate;
  }
  return $total;
}

sub yard_buildable_data {
  my ($yard_ids, $rates) = @_;
  my %data;
  for my $yard_id (@{$yard_ids || []}) {
    my $yb = eval { $client->yard_buildable($yard_id) };
    if (my $e = Exception::Class->caught('LacunaRPCException')) {
      emit_debug("yard_buildable failed for $yard_id: " . $e->error);
      next;
    }
    die $@ if $@;
    next unless $yb && $yb->{buildable};
    # Every listed type counts as buildable: a `can => 0` entry only means no
    # dock or store is free at this instant, while its attributes and cost
    # describe what the yard CAN build (a queued build starts once a dock
    # frees).  can_now tracks the yards that could start immediately.
    for my $type (keys %{$yb->{buildable}}) {
      my $entry = $yb->{buildable}{$type};
      my $d = $data{$type} ||= { buildable => 0, can_now => 0,
                                  attributes => {}, build_time => undef };
      $d->{buildable}++;
      $d->{can_now}++ if $entry->{can};
      for my $stat (qw(speed stealth hold_size combat berth_level)) {
        my $value = $entry->{attributes}{$stat} // 0;
        $d->{attributes}{$stat} = $value
          if !defined($d->{attributes}{$stat}) || $value > $d->{attributes}{$stat};
      }
      my $cost_time = accumulation_time($entry->{cost}, $rates, 'skip');
      $d->{build_time} = $cost_time
        if !defined($d->{build_time}) || $cost_time < $d->{build_time};
    }
  }
  return \%data;
}

sub ship_trade_useless {
  my ($rewards, $objectives, $context) = @_;
  my $specs = $context->{prioritized_ship_specs} or return;
  my $rates = $context->{rates} or return;
  my $yards = $context->{yard_buildable} or return;
  return unless @{$rewards->{ships} || []};
  return if @{$rewards->{plans} || []} || %{$rewards->{glyphs} || {}}
         || $rewards->{essentia} || $rewards->{happiness};
  my $pay = accumulation_time($objectives->{resources}, $rates, 'inf');
  my $get = accumulation_time($rewards->{resources}, $rates, 'skip');
  for my $ship (@{$rewards->{ships}}) {
    my $yard = $yards->{$ship->{type}};
    return unless $yard && $yard->{buildable};
    for my $spec (@{$specs->{$ship->{type}} || []}) {
      for my $stat (qw(speed stealth hold_size combat berth_level)) {
        return if ($yard->{attributes}{$stat} || 0) < ($spec->{$stat} || 0)
               && ($ship->{$stat} || 0) >= ($spec->{$stat} || 0);
      }
    }
    $get += ($yard->{build_time} // 9e9) * ($ship->{quantity} || 1);
  }
  return sprintf("pays %.1fh of accumulation for ships and resources worth %.1fh", $pay, $get)
    if $pay > $get;
  return;
}

sub glyph_plan_keys {
  my $plan_pm = File::Spec->catfile($server_lib_dir, 'Lacuna', 'DB', 'Result', 'Plan.pm');
  return () unless -f $plan_pm;
  open(my $fh, '<', $plan_pm) or return ();
  my @keys;
  while (my $line = <$fh>) {
    next if $line =~ /^\s*#/;
    next unless $line =~ /^\s*'(Lacuna::DB::Result::Building[^']*)'\s*=>/;
    my $class = $1;
    $class =~ s/HallsOfVrbansk.*\z/HallsOfVrbansk/;
    push @keys, plan_class_key($class);
  }
  close $fh;
  return @keys;
}

sub halls_upgrade_keys {
  my $building_dir = File::Spec->catfile($server_lib_dir, 'Lacuna', 'DB', 'Result', 'Building');
  return () unless -d $building_dir;
  require File::Find;
  my @keys;
  File::Find::find(sub {
    no warnings qw(once);
    return unless /\.pm\z/;
    return unless -f $_;
    open(my $fh, '<', $_) or return;
    my $found;
    while (my $line = <$fh>) {
      if ($line =~ /UpgradeWithHalls/) {
        $found = 1;
        last;
      }
    }
    close $fh;
    return unless $found;
    (my $rel = $File::Find::name) =~ s/.*Building[\/\\]//;
    $rel =~ s/\.pm\z//;
    $rel =~ s/[\/\\]/::/g;
    push @keys, plan_class_key($rel);
  }, $building_dir);
  return @keys;
}

sub glyph_halls_plan_keys {
  return %glyph_halls_cache if %glyph_halls_cache;
  %glyph_halls_cache = map { $_ => 1 } (glyph_plan_keys(), halls_upgrade_keys());
  return %glyph_halls_cache;
}

sub rewards_glyph_halls {
  my $rewards = shift;
  my %keys = glyph_halls_plan_keys();
  for my $plan (@{$rewards->{plans} || []}) {
    my $key = plan_class_key($plan->{class_name});
    return $plan->{class_name} if $keys{$key};
  }
  return;
}

sub sync_and_report_arrivals {
  my $body_ids = shift;
  my $arrivals = $client->trade_arrivals($body_ids);
  for my $body_id (@$body_ids) {
    my @pending = @{$arrivals->{$body_id} || []};
    next unless @pending;
    my ($known_cargo, $known_bare, $unknown) = (0, 0, 0);
    for my $arrival (@pending) {
      if    ($arrival->{known} && $arrival->{cargo} && @{$arrival->{cargo}}) { $known_cargo++ }
      elsif ($arrival->{known})                                            { $known_bare++ }
      else                                                                 { $unknown++ }
    }
    $current_body_name = $body_name{$body_id} || $body_id;
    emit_debug(sprintf("arriving: %d known with cargo, %d known, %d unknown; next %s",
                  $known_cargo, $known_bare, $unknown,
                  $pending[0]{eta} ? Client::format_time($pending[0]{eta}) : '?'));
    if ($debug) {
      for my $arrival (@pending) {
        emit_debug(sprintf("  ship %s eta %s known=%d has_cargo=%d type=%s",
                            $arrival->{ship_id} // '?',
                            $arrival->{eta} ? Client::format_time($arrival->{eta}) : '?',
                            $arrival->{known} ? 1 : 0,
                            ($arrival->{cargo} && @{$arrival->{cargo}}) ? 1 : 0,
                            $arrival->{type} // ($arrival->{is_ally} ? 'ally' : 'unknown')));
      }
    }
  }
  $current_body_name = undef;
  return;
}

sub needed_set_from_records {
  my @lcot_parsed = lcot_objectives_from_files();
  my $cutoff = time() - $lookback_days * 86400;
  for my $rec (all_records($missions_dir)) {
    my $rewards = parse_items($rec->{rewards});
    next unless grep { lcot_letter($_->{class_name}) } @{$rewards->{plans}};
    next unless ($rec->{last_seen_epoch} || 0) >= $cutoff;
    push @lcot_parsed, parse_items($rec->{objectives});
  }
  return union_needed(@lcot_parsed);
}

sub classification_for {
  my ($rewards, $objectives, $needed, $outstanding, $context) = @_;
  $context ||= {};
  my ($class, $detail, $reason) = classify_rewards($rewards, $needed);
  my $glyph_halls = rewards_glyph_halls($rewards);
  if ($class eq 'lcot') {
    return (lcot => ($outstanding->{$detail} ? 0 : 1), $reason, $detail);
  }
  elsif ($glyph_halls) {
    return (useful => 2, "glyph/halls plan $glyph_halls", undef);
  }
  my $bad_trade = trade_useless($rewards, $objectives, $context);
  return (useless => 9, "bad trade: $bad_trade", undef) if $bad_trade;
  my $bad_ship_trade = ship_trade_useless($rewards, $objectives, $context);
  return (useless => 9, "bad trade: $bad_ship_trade", undef) if $bad_ship_trade;
  return ($class => ($class eq 'useful' ? 3 : 9), $reason, undef);
}

sub classify_vended {
  my ($vended, $needed, $outstanding, $context) = @_;
  my %outstanding = map { $_ => 1 } @$outstanding;
  my @work;
  for my $id (sort keys %$vended) {
    my $entry     = $vended->{$id};
    my $rec       = $entry->{rec};
    my $rewards   = parse_items($entry->{mission}{rewards});
    my $objectives = parse_items($entry->{mission}{objectives});
    my ($class, $priority, $reason, $letter)
      = classification_for($rewards, $objectives, $needed, \%outstanding, $context);
    $rec->{classification}         = $class;
    $rec->{classification_reason}  = $reason;
    $rec->{priority}               = $priority;
    if (defined $letter) {
      $rec->{lcot_letter} = $letter;
    }
    $entry->{class} = $class;
    push @work, $entry;
    write_json_file(record_path($missions_dir, $rec), $rec);
  }
  return @work;
}

sub refresh_classifications {
  my ($needed, $outstanding, $context) = @_;
  my %outstanding = map { $_ => 1 } @$outstanding;
  my $changed = 0;
  for my $rec (all_records($missions_dir)) {
    next unless $rec->{rewards};
    my $rewards    = parse_items($rec->{rewards});
    my $objectives = parse_items($rec->{objectives});
    my ($class, $priority, $reason, $letter)
      = classification_for($rewards, $objectives, $needed, \%outstanding, $context);
    next if ($rec->{classification}        // '') eq $class
         && ($rec->{priority}              // -1) == $priority
         && ($rec->{classification_reason} // '') eq $reason;
    $rec->{classification}        = $class;
    $rec->{priority}             = $priority;
    $rec->{classification_reason} = $reason;
    $rec->{lcot_letter}          = $letter if defined $letter;
    write_json_file(record_path($missions_dir, $rec), $rec);
    $changed++;
    emit_debug("reclassified $rec->{name} (id $rec->{id}): $class");
  }
  return $changed;
}

sub record_action {
  my ($rec, $action) = @_;
  $action->{time} = now_stamp();
  push @{$rec->{actions}}, $action;
  return;
}

sub body_ships {
  my $body_id = shift;
  my $result = eval { $client->port_all_ships($body_id) };
  if (my $e = Exception::Class->caught('LacunaRPCException')) {
    emit_debug("ships fetch failed for $body_id: " . $e->error);
    return [];
  }
  die $@ if $@;
  return $result ? $result->{ships} || [] : [];
}

sub fleet_eta_from_actions {
  my ($rec, $mv) = @_;
  my $best;
  for my $action (@{$rec->{actions} || []}) {
    next unless $action->{action} eq 'send';
    next unless defined $action->{x} && defined $action->{y};
    next unless $action->{x} == $mv->{x} && $action->{y} == $mv->{y};
    next unless ($action->{ship_type} || '') eq $mv->{ship_type};
    $best = $action->{eta} if $action->{eta} && (!defined($best) || $action->{eta} > $best);
  }
  return $best;
}

sub transit_to_target {
  my ($ships, $mv) = @_;
  for my $ship (@$ships) {
    next unless ($ship->{task} || '') eq 'Travelling';
    next unless ($ship->{type} || '') eq $mv->{ship_type};
    my $to = $ship->{to} or next;
    next unless defined $to->{x} && defined $to->{y};
    return 1 if $to->{x} == $mv->{x} && $to->{y} == $mv->{y};
    return 1 if ($to->{name} || '') eq $mv->{target_name};
  }
  return 0;
}

sub nearest_body_with_docked {
  my ($ships_by_body, $mv) = @_;
  my ($best_body, $best_ship, $best_dist);
  for my $body_id (keys %$ships_by_body) {
    next if $excluded{$body_id};
    my $coords = $body_coords{$body_id} or next;
    for my $ship (@{$ships_by_body->{$body_id}}) {
      next unless ($ship->{task} || '') eq 'Docked';
      next unless ($ship->{type} || '') eq $mv->{ship_type};
      my $dist = ($coords->[0] - $mv->{x}) ** 2 + ($coords->[1] - $mv->{y}) ** 2;
      if (!defined($best_dist) || $dist < $best_dist) {
        $best_body = $body_id;
        $best_ship = $ship;
        $best_dist = $dist;
      }
    }
  }
  return ($best_body, $best_ship);
}

sub open_star_db {
  return $star_db if $star_db;
  return if $star_db_failed;
  if (-f $db_file) {
    my $dbh = eval {
      DBI->connect("dbi:SQLite:dbname=$db_file", undef, undef,
                   { RaiseError => 0, PrintError => 0 });
    };
    if ($dbh) {
      $star_db = $dbh;
      return $star_db;
    }
  }
  $star_db_failed = 1;
  emit("star database $db_file unavailable; sending without the recently-probed check", "db");
  return;
}

# Whether stars.db says a ship of this movement's type already arrived at its
# target recently enough for the server to count it.  Star targets use the
# probe data that a probe arrival ingests (orbitals.last_checked); body targets
# use the scanner arrival mails that "star_db_util.pl --scan-mail" records
# (orbitals.last_scanned).
sub recently_probed_or_scanned_in_db {
  my $mv = shift;
  my $dbh = open_star_db() or return;
  my $cutoff = strftime('%Y-%m-%d %H:%M:%S', gmtime(time() - $recent_arrival_window));
  my ($star_id) = $dbh->selectrow_array(
    q{select id from stars where x = ? and y = ?}, {}, $mv->{x}, $mv->{y});
  if (defined $star_id) {
    return unless ($mv->{ship_type} || '') eq 'probe';
    my ($checked) = $dbh->selectrow_array(
      q{select max(last_checked) from orbitals where star_id = ?}, {}, $star_id);
    return (defined($checked) && $checked ge $cutoff) ? 1 : 0;
  }
  my ($scanned) = $dbh->selectrow_array(
    q{select last_scanned from orbitals where x = ? and y = ?}, {}, $mv->{x}, $mv->{y});
  return unless defined $scanned;
  return unless ($mv->{ship_type} || '') eq 'scanner';
  return $scanned ge $cutoff ? 1 : 0;
}

sub db_skip_recorded {
  my ($rec, $mv) = @_;
  for my $action (@{$rec->{actions} || []}) {
    next unless ($action->{action} || '') eq 'db_skip';
    next unless ($action->{ship_type} || '') eq ($mv->{ship_type} || '');
    next unless defined($action->{x}) && $action->{x} == $mv->{x};
    next unless defined($action->{y}) && $action->{y} == $mv->{y};
    return 1;
  }
  return;
}

sub orbital_row_missing {
  my ($x, $y) = @_;
  my $dbh = open_star_db() or return;
  my ($exists) = $dbh->selectrow_array(
    q{select 1 from orbitals where x = ? and y = ?}, {}, $x, $y);
  return $exists ? 0 : 1;
}

sub closest_star_to {
  my ($x, $y) = @_;
  my $dbh = open_star_db() or return;
  my ($id, $name, $sx, $sy) = $dbh->selectrow_array(
    # CAST(? AS NUMERIC): DBD::SQLite binds params as TEXT, which would
    # otherwise lose to numeric values in SQLite's type ordering.
    q{select id, name, x, y from stars
      where (x - ?) * (x - ?) + (y - ?) * (y - ?) <= CAST(? AS NUMERIC)
      order by (x - ?) * (x - ?) + (y - ?) * (y - ?), id asc limit 1},
    {}, $x, $x, $y, $y, $ingest_probe_star_cutoff, $x, $x, $y, $y);
  return unless defined $sx;
  return { id => $id, name => $name, x => $sx, y => $sy };
}

sub probe_sent_for {
  my ($rec, $star) = @_;
  for my $action (@{$rec->{actions} || []}) {
    next unless ($action->{action} || '') eq 'probe';
    next unless defined($action->{x}) && $action->{x} == $star->{x};
    next unless defined($action->{y}) && $action->{y} == $star->{y};
    return 1;
  }
  return;
}

# Scanner and surveyor targets only reach stars.db after their system has
# been probed and ingested.  Without an orbitals row the arrival mail cannot
# be recorded by "star_db_util.pl --scan-mail", so pair the send with a probe
# to the system's star: the probe's ingest creates the row that lets a later
# scan-mail run record this very arrival.
sub send_ingest_probe {
  my ($entry, $mv, $ships_by_body) = @_;
  my $rec = $entry->{rec};
  return unless ($mv->{ship_type} || '') =~ /^(?:scanner|surveyor)$/;
  return unless orbital_row_missing($mv->{x}, $mv->{y});
  my $star = closest_star_to($mv->{x}, $mv->{y});
  unless ($star) {
    record_action($rec, { action => 'probe',
                          result => 'error: no star within '
                          . int(sqrt($ingest_probe_star_cutoff))
                          . " of ($mv->{x},$mv->{y}) in $db_file" });
    return;
  }
  my $probe_mv = { ship_type => 'probe', x => $star->{x}, y => $star->{y},
                   target_name => $star->{name} };
  for my $body_id (keys %$ships_by_body) {
    return if transit_to_target($ships_by_body->{$body_id} || [], $probe_mv);
  }
  return if probe_sent_for($rec, $star);
  my ($from_body, $probe) = nearest_body_with_docked($ships_by_body, $probe_mv);
  unless ($probe) {
    record_action($rec, { action => 'probe',
                          result => "error: no docked probe to ingest $star->{name}" });
    return;
  }
  emit_debug("sending probe to $star->{name} ($star->{x},$star->{y}) from $from_body"
       . " so the scan of $mv->{target_name} can be recorded later");
  if ($noaction) {
    record_action($rec, { action => 'probe', x => $star->{x}, y => $star->{y},
                          ship_id => $probe->{id}, result => 'simulated',
                          eta => time() + 3600 });
    add_mission_action($entry, 'sent probe');
    mark_ship_in_flight($probe, $probe_mv);
    return;
  }
  my $result = eval { $client->send_ship($probe->{id}, { x => $star->{x}, y => $star->{y} }) };
  if (my $e = Exception::Class->caught('LacunaRPCException')) {
    record_action($rec, { action => 'probe', x => $star->{x}, y => $star->{y},
                          ship_id => $probe->{id},
                          result => 'error: ' . $e->error });
    return;
  }
  die $@ if $@;
  my $eta = Client::parse_time($result->{ship}{date_arrives}) || (time() + 3600);
  record_action($rec, { action => 'probe', x => $star->{x}, y => $star->{y},
                        ship_id => $probe->{id}, star => $star->{name},
                        result => 'ok', eta => $eta });
  add_mission_action($entry, 'sent probe');
  mark_ship_in_flight($probe, $probe_mv);
  emit_debug(sprintf("sent probe %d to %s, arrives %s",
                     $probe->{id}, $star->{name}, Client::format_time($eta)));
  return 'sent';
}

sub mark_ship_in_flight {
  my ($ship, $mv) = @_;
  $ship->{task} = 'Travelling';
  $ship->{to} = { name => $mv->{target_name}, x => $mv->{x}, y => $mv->{y} } if $mv;
  return;
}

sub send_fleet_movement {
  my ($entry, $mv, $ships_by_body) = @_;
  my $rec = $entry->{rec};
  my ($from_body, $ship) = nearest_body_with_docked($ships_by_body, $mv);
  unless ($ship) {
    report_missing_ship_type($mv->{ship_type}, $entry);
    return 'missing_ship';
  }
  emit_debug("sending $mv->{ship_type} to $mv->{target_name} ($mv->{x},$mv->{y}) from $from_body");
  if ($noaction) {
    record_action($rec, {
      action => 'send', ship_type => $mv->{ship_type},
      x => $mv->{x}, y => $mv->{y}, ship_id => $ship->{id},
      result => 'simulated', eta => time() + 3600,
    });
    add_mission_action($entry, "sent $mv->{ship_type}");
    mark_ship_in_flight($ship, $mv);
    send_ingest_probe($entry, $mv, $ships_by_body);
    return 'simulated';
  }
  my $result = eval { $client->send_ship($ship->{id}, { x => $mv->{x}, y => $mv->{y} }) };
  if (my $e = Exception::Class->caught('LacunaRPCException')) {
    emit_debug("send $mv->{ship_type} to $mv->{target_name}: " . $e->error);
    record_action($rec, {
      action => 'send', ship_type => $mv->{ship_type}, x => $mv->{x}, y => $mv->{y},
      ship_id => $ship->{id},
      result => 'error: ' . $e->error,
    });
    mark_ship_in_flight($ship) if $e->error =~ /ship is busy/i;
    return 'error';
  }
  die $@ if $@;
  my $eta = Client::parse_time($result->{ship}{date_arrives}) || (time() + 3600);
  record_action($rec, {
    action => 'send', ship_type => $mv->{ship_type}, x => $mv->{x}, y => $mv->{y},
    ship_id => $ship->{id}, result => 'ok', eta => $eta,
  });
  add_mission_action($entry, "sent $mv->{ship_type}");
  mark_ship_in_flight($ship, $mv);
  send_ingest_probe($entry, $mv, $ships_by_body);
  emit_debug(sprintf("sent ship %d, arrives %s", $ship->{id}, Client::format_time($eta)));
  return 'sent';
}

sub report_missing_ship_type {
  my ($type, $entry) = @_;
  my $rec = $entry->{rec};
  my $note = $missing_ship_reported{$type};
  unless ($note) {
    my $buildable = 0;
    for my $body_id (keys %yards_for) {
      for my $yard_id (@{$yards_for{$body_id}}) {
        my $yb = eval { $client->yard_buildable($yard_id) };
        next unless $yb;
        # A listed type with can => 0 (docks full right now) is still buildable;
        # a queued build starts once a dock frees up.
        $buildable = 1 if $yb->{buildable}{$type};
      }
    }
    $note = $buildable
      ? "no docked $type anywhere; add a 'shipbuild $type' queue line to build one"
      : "no docked $type anywhere and it is not buildable; it must come from another mission or the exchange";
    $missing_ship_reported{$type} = $note;
    emit_debug("$rec->{name}: $note");
  }
  record_action($rec, { action => 'blocker', note => $note });
  return;
}

sub anchor_stored {
  my $anchor_id = shift;
  my $entry = $client->trade_stored_resources($anchor_id, stale => $stored_ttl * 60);
  return $entry && $entry->{resources} ? $entry->{resources} : {};
}

sub trade_ship_for {
  my ($body_id, $types_override) = @_;
  return if $excluded{$body_id};
  my %types = $types_override ? %$types_override : Client::trade_ship_types();
  my @candidates = grep {
    ($_->{task} || '') eq 'Docked'
    && ($_->{hold_size} || 0) > 0
    && $types{$_->{type} || ''}
  } @{$ships_by_body{$body_id} || []};
  return (sort { ($b->{hold_size} || 0) <=> ($a->{hold_size} || 0) } @candidates)[0];
}

sub resolve_exclusions {
  %excluded = ();
  return unless @exclude_body_names;
  for my $name (@exclude_body_names) {
    my $id = eval { $client->match_planet($name) };
    if (my $e = Exception::Class->caught('LacunaRPCException')) {
      emit("$name no longer exists; ignoring the exclusion", "exclude");
      next;
    }
    die $@ if $@;
    next unless $id;
    $excluded{$id} = 1;
    emit("excluding $name (id $id) from all logistics", "exclude");
  }
  return;
}

sub transmute_resource {
  my ($entry, $anchor_id, $have_res, $want_res, $quantity, $essentia) = @_;
  my $rec = $entry->{rec};
  return '' unless $anchor_id == ($sst_body_id || -1) && $transporter_for{$anchor_id};
  return '' unless $transmute_cap > 0;
  return '' if $essentia - 3 < $essentia_floor;
  my $stored = anchor_stored($anchor_id);
  return '' unless ($stored->{$have_res} || 0) > $quantity;
  emit_debug("transmuting $quantity $have_res into $want_res on " . body_label($anchor_id)
       . " (3 essentia)");
  if ($noaction) {
    record_action($rec, { action => 'transmute', have => $have_res, want => $want_res,
                           quantity => $quantity, result => 'simulated' });
    add_mission_action($entry, 'transmuted resource', $quantity);
    $transmute_cap--;
    return 'simulated';
  }
  my $ok = eval {
    $client->call(transporter => trade_one_for_one =>
                  $transporter_for{$anchor_id}, $have_res, $want_res, $quantity);
    1;
  };
  if (my $e = Exception::Class->caught('LacunaRPCException')) {
    emit_debug("transmute: " . $e->error);
    record_action($rec, { action => 'transmute', have => $have_res, want => $want_res,
                          quantity => $quantity, result => 'error: ' . $e->error });
    return '';
  }
  die $@ if $@;
  record_action($rec, { action => 'transmute', have => $have_res, want => $want_res,
                        quantity => $quantity, result => 'ok' });
  add_mission_action($entry, 'transmuted resource', $quantity);
  $client->trade_stored_delta($anchor_id, { $have_res => -$quantity, $want_res => $quantity });
  $transmute_cap--;
  return 'transmuted';
}

sub port_slots_free {
  my ($anchor_id, $ships_by_body) = @_;
  my $slots = 2 * sum(@{$ports_for{$anchor_id} || []});
  my $used  = scalar @{$ships_by_body->{$anchor_id} || []};
  return $slots - $used;
}

sub token_cargo_item {
  my $body_id = shift;
  my $stored = $client->trade_stored_resources($body_id, stale => $stored_ttl * 60);
  my $resources = $stored && $stored->{resources} ? $stored->{resources} : {};
  my ($best) = sort { ($resources->{$b} || 0) <=> ($resources->{$a} || 0) || $a cmp $b }
               keys %$resources;
  return { type => ($best || 'water'), quantity => 1 };
}

sub transfer_push {
  my ($entry, $from_body, $anchor_id, $items, $options, $ships, $carrier) = @_;
  my $rec = $entry->{rec};
  if ($noaction) {
    record_action($rec, { action => 'transfer', ship_id => $_->{id},
                           result => 'simulated', eta => time() + 3600 }) for @$ships;
    add_mission_action($entry, ($carrier ? 'carried ' : 'pushed ') . ($_->{type} || 'ship'))
      for @$ships;
    mark_ship_in_flight($_) for @$ships;
    mark_ship_in_flight($carrier) if $carrier;
    return 'simulated';
  }
  my $result = eval {
    $client->trade_push($trade_for{$from_body}, $anchor_id, $items, $options);
  };
  if (my $e = Exception::Class->caught('LacunaRPCException')) {
    my $error = $e->error;
    emit_debug("transfer push to " . body_label($anchor_id) . ": $error");
    record_action($rec, { action => 'transfer', ship_id => $_->{id},
                          result => "error: $error" }) for @$ships;
    return '';
  }
  die $@ if $@;
  my $fleet = ($result || {})->{ship} || ($result || {})->{fleet} || {};
  my $eta = Client::parse_time($fleet->{date_arrives}) || (time() + 3600);
  record_action($rec, { action => 'transfer', ship_id => $_->{id},
                        result => 'ok', eta => $eta }) for @$ships;
  add_mission_action($entry, ($carrier ? 'carried ' : 'pushed ') . ($_->{type} || 'ship'))
    for @$ships;
  mark_ship_in_flight($_) for @$ships;
  mark_ship_in_flight($carrier) if $carrier;
  return 'pushed';
}

sub transfer_ships {
  my ($entry, $specs, $anchor_id, $ships_by_body, $body_ids) = @_;
  my $rec = $entry->{rec};
  my $would = mirror_consume($ships_by_body->{$anchor_id} || [], $specs, 'name');
  return 'ok' if $would->{pass};
  my $have = scalar @{$would->{ids}};
  my $need = sum(map { $_->{quantity} } @{merge_specs($specs)});
  return 'ok' if $have >= $need;
  my $short  = $need - $have;
  my $free   = port_slots_free($anchor_id, $ships_by_body);
  my $slots  = max(0, min($short, $free));
  my %trade_types = Client::trade_ship_types();
  my $moved = 0;
  for my $body_id (@$body_ids) {
    last if $slots <= 0;
    next unless $body_id != $anchor_id;
    next if $excluded{$body_id};
    next unless $trade_for{$body_id};
    my @spare = grep {
      ($_->{task} || '') eq 'Docked'
    } @{$ships_by_body{$body_id} || []};
    my (%selected, @self_fly, @carried);
    for my $spec (@$specs) {
      for my $ship (@spare) {
        last if @self_fly + @carried >= $slots;
        next unless ship_meets_spec($ship, $spec);
        next if $selected{$ship->{id}};
        $selected{$ship->{id}} = 1;
        if ($trade_types{$ship->{type} || ''}) {
          push @self_fly, $ship;
        }
        else {
          push @carried, $ship;
        }
      }
    }
    next unless @self_fly || @carried;
    for my $ship (@self_fly) {
      emit_debug("transferring $ship->{type} $ship->{id} from " . body_label($body_id)
           . " to anchor " . body_label($anchor_id));
      my $result = transfer_push($entry, $body_id, $anchor_id,
                                 [ token_cargo_item($body_id) ],
                                 { ship_id => $ship->{id}, stay => 1 },
                                 [ $ship ]);
      if ($result) {
        $moved++;
        $slots--;
      }
    }
    next unless @carried;
    my @carriers = map { [ $_, int(($_->{hold_size} || 0) / $ship_cargo_space) ] }
                   grep { !$selected{$_->{id}}
                          && ($_->{hold_size} || 0) >= $ship_cargo_space }
                   sort { ($b->{hold_size} || 0) <=> ($a->{hold_size} || 0) }
                   grep { $trade_types{$_->{type} || ''} } @spare;
    while (@carried) {
      my $pair = shift @carriers;
      last unless $pair;
      my ($carrier, $capacity) = @$pair;
      my @batch = splice(@carried, 0, $capacity);
      emit_debug("carrying " . join(", ", map { "$_->{type} $_->{id}" } @batch)
           . " from " . body_label($body_id) . " to anchor " . body_label($anchor_id)
           . " on $carrier->{type} $carrier->{id}");
      my $result = transfer_push($entry, $body_id, $anchor_id,
                                 [ map { { type => 'ship', ship_id => $_->{id} } } @batch ],
                                 { ship_id => $carrier->{id}, stay => 0 },
                                 \@batch, $carrier);
      if ($result) {
        $moved++;
        $slots -= scalar @batch;
      }
      else {
        unshift @carried, @batch;
        last;
      }
    }
    if (@carried) {
      my $note = "no docked trade ship with $ship_cargo_space hold space at "
               . body_label($body_id) . " to carry "
               . join(", ", map { "$_->{type} $_->{id}" } @carried);
      emit_debug($note);
      record_action($rec, { action => 'transfer', result => "error: $note" });
    }
  }
  return $moved ? 'transferred' : '';
}

sub ship_shortfall_entries {
  my ($entry, $specs, $anchor, $ships_by_body) = @_;
  my $would = mirror_consume($ships_by_body->{$anchor} || [], $specs, 'name');
  return () if $would->{pass};
  my @entries;
  for my $message (@{$would->{messages}}) {
    my ($quantity, $type) = $message =~ /^Need (\d+) of (\S+) \(/;
    push @entries, defined $type ? "$quantity $type" : $message;
    next unless defined $type;
    report_missing_ship_type($type, $entry);
  }
  return @entries;
}

sub push_cargo {
  my ($entry, $kind, $anchor_id, $body_ids, $find_cargo) = @_;
  my $rec = $entry->{rec};
  for my $body_id (@$body_ids) {
    next unless $body_id != $anchor_id;
    next if $excluded{$body_id};
    next unless $trade_for{$body_id};
    my $item = $find_cargo->($body_id);
    next unless $item;
    my $ship = trade_ship_for($body_id);
    next unless $ship;
    my ($what, $name) = $kind =~ /^(glyph|plan) (.+)$/;
    my $token = defined($name) ? "hauled $name $what" : "hauled $kind";
    emit_debug("pushing $kind cargo from " . body_label($body_id) . " to "
         . body_label($anchor_id) . " on ship $ship->{id}");
    if ($noaction) {
      record_action($rec, { action => 'push', kind => $kind, from => $body_id,
                             result => 'simulated' });
      add_mission_action($entry, $token, $item->{quantity} || 1);
      mark_ship_in_flight($ship);
      return 'simulated';
    }
    my $result = eval {
      $client->trade_push($trade_for{$body_id}, $anchor_id, [ $item ], { ship_id => $ship->{id} });
    };
    if (my $e = Exception::Class->caught('LacunaRPCException')) {
      emit_debug("push $kind: " . $e->error);
      next;
    }
    die $@ if $@;
    my $eta = Client::parse_time(($result->{ship} || $result->{fleet} || {})->{date_arrives});
    record_action($rec, { action => 'push', kind => $kind, from => $body_id,
                           result => 'ok', eta => $eta });
    add_mission_action($entry, $token, $item->{quantity} || 1);
    mark_ship_in_flight($ship);
    return 'pushed';
  }
  return '';
}

sub fulfill_missions {
  my ($todo, $plan_lists) = @_;
  my @body_ids = sort keys %$plan_lists;
  %missing_ship_reported = ();
  for my $body_id (@body_ids) {
    $ships_by_body{$body_id} = body_ships($body_id) unless $ships_by_body{$body_id};
  }
  my $index = 0;
  while ($index < scalar @$todo) {
    my $entry = $todo->[$index++];
    if (!$noaction && rpc_remaining() <= $fulfill_budget_floor) {
      mission_line($entry, 'deferred (rpc budget)');
      next;
    }
    my $budget_hit = eval { fulfill_one_mission($entry, $plan_lists, \@body_ids); 0 };
    if (my $e = Exception::Class->caught('LacunaRPCBudgetException')) {
      mission_line($entry, 'deferred (rpc budget)');
      while ($index < scalar @$todo) {
        mission_line($todo->[$index++], 'deferred (rpc budget)');
      }
      last;
    }
    die $@ if $@;
  }
  return;
}

sub fulfill_one_mission {
  my ($entry, $plan_lists, $body_ids_ref) = @_;
  my @body_ids = @$body_ids_ref;
  my $rec      = $entry->{rec};
  my $on       = $entry->{on}[0];
  my $anchor   = $on->{body_id};
  my $building = $on->{building_id};
  $current_body_name = $body_name{$anchor} || $anchor;
  my $objectives = parse_items($entry->{mission}{objectives});
  if ($excluded{$anchor}) {
    record_action($rec, { action => 'blocker', note => 'anchor excluded (abandoning)' });
    write_json_file(record_path($missions_dir, $rec), $rec);
    mission_line($entry, 'excluded anchor');
    return;
  }
  emit_debug("fulfilling $rec->{name} (id $rec->{id})");
  my $pending = 0;
  my $hard_blocker = 0;
  my @short;
  my @ship_short;

    for my $mv (@{$objectives->{fleet_movement}}) {
      my $eta = fleet_eta_from_actions($rec, $mv);
      if ($eta && $eta <= time()) {
        emit_debug("fleet movement $mv->{ship_type} -> $mv->{target_name}: arrival recorded");
        next;
      }
      my $in_transit = 0;
      for my $body_id (@body_ids) {
        $in_transit ||= transit_to_target($ships_by_body{$body_id} || [], $mv);
      }
      if ($in_transit) {
        emit_debug("fleet movement $mv->{ship_type} -> $mv->{target_name}: already in transit");
        next;
      }
      if (recently_probed_or_scanned_in_db($mv)) {
        unless (db_skip_recorded($rec, $mv)) {
          emit_debug("stars.db shows a $mv->{ship_type} arrived at $mv->{target_name} within "
                .int($recent_arrival_window / 86400)." days; not sending");
          record_action($rec, { action => 'db_skip', ship_type => $mv->{ship_type},
                                x => $mv->{x}, y => $mv->{y},
                                result => 'recently_probed_or_scanned' });
        }
        next;
      }
      my $result = send_fleet_movement($entry, $mv, \%ships_by_body);
      if ($result =~ /^(?:sent|simulated)$/) {
        $pending++;
      }
      elsif ($result eq 'missing_ship') {
        $pending++;
        $hard_blocker = 1;
        push @short, "no $mv->{ship_type} for fleet movement";
        push @ship_short, "no $mv->{ship_type} for fleet movement";
      }
      elsif ($result eq 'error') {
        $pending++;
      }
    }

    my $anchor_happiness = eval { $client->body_status($anchor)->{happiness} } || 0;
    if ($objectives->{happiness} && $anchor_happiness < $objectives->{happiness}) {
      $hard_blocker = 1;
      push @short, ($objectives->{happiness} - $anchor_happiness) . " happiness";
    }

    my $essentia = $client->empire_status->{essentia} || 0;
    if ($objectives->{essentia} && $essentia < $objectives->{essentia}) {
      $hard_blocker = 1;
      push @short, ($objectives->{essentia} - $essentia) . " essentia";
    }

    if (@{$objectives->{ships}}) {
      my $result = transfer_ships($entry, $objectives->{ships}, $anchor, \%ships_by_body, \@body_ids);
      $pending++ if $result && $result ne 'ok';
      my @ship_shortfall = ship_shortfall_entries($entry, $objectives->{ships}, $anchor, \%ships_by_body);
      if (@ship_shortfall) {
        $hard_blocker = 1;
        push @short, @ship_shortfall;
        push @ship_short, @ship_shortfall;
      }
      $ships_by_body{$anchor} = body_ships($anchor) if $result && $result ne 'ok';
    }

    for my $glyph_type (sort keys %{$objectives->{glyphs}}) {
      my $need = $objectives->{glyphs}{$glyph_type};
      my $have = 0;
      my $anchor_glyphs = eval { $client->glyph_list($anchor) };
      if ($anchor_glyphs) {
        ($have) = map { $_->{quantity} } grep { $_->{name} eq $glyph_type }
                  @{$anchor_glyphs->{glyphs} || []};
        $have //= 0;
      }
      next if $have >= $need;
      my $short = $need - $have;
      my $result = push_cargo($entry, "glyph $glyph_type", $anchor, \@body_ids, sub {
        my $body_id = shift;
        my $glyphs = eval { $client->glyph_list($body_id) };
        return unless $glyphs;
        my ($found) = grep { $_->{name} eq $glyph_type && $_->{quantity} >= $short }
                      @{$glyphs->{glyphs} || []};
        return $found ? { type => 'glyph', name => $glyph_type, quantity => $short } : undef;
      });
      if ($result) {
        $pending++;
      }
      else {
        $hard_blocker = 1;
        push @short, "$short $glyph_type glyphs";
      }
    }

    for my $spec (@{$objectives->{plans}}) {
      my $have = 0;
      my $anchor_plans = $plan_lists->{$anchor} || {};
      for my $plan (@{$anchor_plans->{plans} || []}) {
        next unless ($plan->{name} || '') eq $spec->{class_name};
        next unless ($plan->{level} || 0) >= $spec->{level};
        next unless ($plan->{extra_build_level} || 0) >= $spec->{extra};
        $have += $plan->{quantity} || 0;
      }
      next if $have >= $spec->{quantity};
      my $short = $spec->{quantity} - $have;
      my $result = push_cargo($entry, "plan $spec->{class_name}", $anchor, \@body_ids, sub {
        my $body_id = shift;
        my $plans = $plan_lists->{$body_id} or return;
        my ($found) = grep {
          ($_->{name} || '') eq $spec->{class_name}
          && ($_->{level} || 0) >= $spec->{level}
          && ($_->{extra_build_level} || 0) >= $spec->{extra}
        } @{$plans->{plans} || []};
        return $found ? { type => 'plan', plan_type => $found->{plan_type},
                          quantity => min($short, $found->{quantity} || 1) } : undef;
      });
      if ($result) {
        $pending++;
      }
      else {
        $hard_blocker = 1;
        push @short, "$short $spec->{class_name} plans";
      }
    }

    my %transmuted;
    my $stored = anchor_stored($anchor);
    my @short_resources;
    for my $resource (sort keys %{$objectives->{resources}}) {
      my $need = $objectives->{resources}{$resource};
      next if ($stored->{$resource} || 0) >= $need;
      push @short_resources, $resource;
    }

    if (@short_resources && !$hard_blocker && $transmute_cap > 0) {
      for my $resource (@short_resources) {
        last if $transmute_cap <= 0;
        my $need = $objectives->{resources}{$resource};
        my $short = $need - ($stored->{$resource} || 0);
        next if $short <= 0;
        my ($have_res) = sort { ($stored->{$b} || 0) <=> ($stored->{$a} || 0) }
                         grep { $_ ne $resource }
                         sort keys %$stored;
        next unless $have_res;
        my $result = transmute_resource($entry, $anchor, $have_res, $resource,
                                        $short, $essentia);
        next unless $result;
        $pending++;
        $essentia -= 3;
        $transmuted{$resource} = 1;
        $stored = anchor_stored($anchor);
      }
    }

    for my $resource (@short_resources) {
      next if $transmuted{$resource};
      push @short, ($objectives->{resources}{$resource} - ($stored->{$resource} || 0))
                   . " $resource";
    }

    if (@short) {
      my $note = "short " . join(", ", @short);
      emit_debug("$rec->{name}: $note");
      record_action($rec, { action => 'blocker', note => $note });
      $pending++;
    }

    write_json_file(record_path($missions_dir, $rec), $rec);
    if (!$pending) {
      if (@{$objectives->{ships}}) {
        my $renames = protective_renames($entry, $objectives->{ships}, $anchor, \%ships_by_body);
        if (!$renames) {
          mission_line($entry, 'waiting on arrivals');
          return;
        }
      }
      attempt_completion($entry, $building, $objectives, \%ships_by_body, $anchor);
    }

    my ($result, $detail);
    if ($entry->{completed}) {
      $result = 'completed';
    }
    elsif ($entry->{gone}) {
      $result = 'gone';
      $detail = $entry->{gone_note};
    }
    elsif (@short) {
      $result = @ship_short ? 'blocked missing ships' : 'blocked waiting on resources';
      $detail = join(", ", @short);
    }
    elsif ($entry->{completion_eta_pending} || $entry->{fleet_handled}) {
      $result = 'waiting on arrivals';
    }
    elsif ($entry->{completion_ship_short}) {
      $result = 'blocked missing ships';
    }
    elsif (my $note = $entry->{completion_note}) {
      $result = 'blocked waiting on resources';
      $detail = $note;
    }
    elsif ($entry->{completion_simulated}) {
      $result = 'completed';
    }
    else {
      $result = 'waiting on arrivals';
    }
    mission_line($entry, $result, $detail);
    return;
}

sub protective_renames {
  my ($entry, $specs, $anchor, $ships_by_body) = @_;
  my $ships = $ships_by_body->{$anchor} || [];
  my $plan = choose_rename_plan($ships, $specs);
  if ($plan->{blocked}) {
    my $rec = $entry->{rec};
    emit_debug("$rec->{name}: cannot align ship consumption without eating keepers; deferring hand-in");
    record_action($rec, { action => 'blocker', note => 'rename plans infeasible' });
    write_json_file(record_path($missions_dir, $rec), $rec);
    return 0;
  }
  return 1 if !$plan->{needed};
  my $rec = $entry->{rec};
  emit_debug(sprintf("%s: %d renames (%s plan) before hand-in",
                $rec->{name}, $plan->{needed}, $plan->{mode}));
  for my $id (sort keys %{$plan->{renames}}) {
    my $name = $plan->{renames}{$id};
    my ($ship) = grep { ($_->{id} || 0) == $id } @$ships;
    if ($noaction) {
      record_action($rec, { action => 'rename', ship_id => $id, name => $name,
                             result => 'simulated' });
      add_mission_action($entry, 'renamed ship');
      next;
    }
    my $ok = eval { $client->name_ship($anchor, $id, $name); 1 };
    if (my $e = Exception::Class->caught('LacunaRPCException')) {
      emit_debug("rename $id: " . $e->error);
      record_action($rec, { action => 'rename', ship_id => $id, name => $name,
                             result => 'error: ' . $e->error });
      next;
    }
    die $@ if $@;
    record_action($rec, { action => 'rename', ship_id => $id, name => $name, result => 'ok' });
    add_mission_action($entry, 'renamed ship');
    ($ship) = grep { ($_->{id} || 0) == $id } @$ships;
    $ship->{name} = $name if $ship;
  }
  write_json_file(record_path($missions_dir, $rec), $rec);
  return 1;
}

sub attempt_completion {
  my ($entry, $building_id, $objectives, $ships_by_body, $anchor) = @_;
  my $rec = $entry->{rec};
  my $eta_pending;
  for my $action (@{$rec->{actions} || []}) {
    $eta_pending = 1 if $action->{eta} && $action->{eta} > time();
  }
  if ($eta_pending) {
    emit_debug("$rec->{name}: waiting for in-flight ships/cargo");
    $entry->{completion_eta_pending} = 1;
    return;
  }
  if (@{$objectives->{ships}}) {
    my $would = mirror_consume($ships_by_body->{$anchor} || [], $objectives->{ships}, 'name');
    unless ($would->{pass}) {
      emit_debug("$rec->{name}: ship objective still short, not attempting");
      $entry->{completion_ship_short} = 1;
      return;
    }
  }
  emit_debug("attempting completion of $rec->{name} (id $rec->{id})");
  if ($noaction) {
    record_action($rec, { action => 'complete', result => 'simulated' });
    write_json_file(record_path($missions_dir, $rec), $rec);
    $entry->{completion_simulated} = 1;
    return;
  }
  my $result = eval { $client->mission_complete($building_id, $rec->{id}) };
  if (my $e = Exception::Class->caught('LacunaRPCException')) {
    my $text = $e->error;
    if ($e->code == 1013) {
      emit_debug("$rec->{name}: not yet completable: $text");
      record_action($rec, { action => 'complete', result => "1013: $text" });
      handle_fleet_shortfall($entry, $text, $ships_by_body);
      $entry->{completion_note} = $text unless $entry->{fleet_handled};
    }
    elsif ($e->code == 1002) {
      emit_debug("$rec->{name}: gone from the server: $text");
      $rec->{status}          = 'no_longer_listed';
      $rec->{status_at}       = now_stamp();
      $rec->{status_evidence} = 'rpc:complete_mission:1002';
      $rec->{status_hint}     = 'likely_sniped_or_expired';
      record_action($rec, { action => 'complete', result => "1002: $text" });
      $entry->{gone} = 1;
      $entry->{gone_note} = $text;
    }
    else {
      emit_debug("$rec->{name}: completion failed: $text");
      record_action($rec, { action => 'complete', result => $e->code . ": $text" });
      $entry->{completion_note} = $e->code . ": " . $text;
    }
    write_json_file(record_path($missions_dir, $rec), $rec);
    return;
  }
  die $@ if $@;
  $rec->{status}          = 'completed';
  $rec->{status_at}       = now_stamp();
  $rec->{status_evidence} = 'rpc:complete_mission:ok';
  record_action($rec, { action => 'complete', result => 'ok' });
  if (%{$objectives->{resources} || {}}) {
    $client->trade_stored_delta($anchor,
      { map { $_ => -($objectives->{resources}{$_} || 0) } keys %{$objectives->{resources}} });
  }
  write_json_file(record_path($missions_dir, $rec), $rec);
  emit_debug("completed: $rec->{name} (id $rec->{id})");
  $entry->{completed} = 1;
  $completed_on{$anchor} = 1;
  return;
}

sub handle_fleet_shortfall {
  my ($entry, $text, $ships_by_body) = @_;
  return unless $text =~ /No (\S+) has arrived at (.*?) \((-?\d+),(-?\d+)\)/;
  my $mv = {
    ship_type   => ship_type_from_display($1),
    target_name => $2,
    x           => $3 + 0,
    y           => $4 + 0,
  };
  my $rec = $entry->{rec};
  for my $body_id (keys %$ships_by_body) {
    if (transit_to_target($ships_by_body->{$body_id} || [], $mv)) {
      emit_debug("a $mv->{ship_type} is already travelling to $mv->{target_name}; waiting for it");
      $entry->{fleet_handled} = 1;
      return;
    }
  }
  my $eta = fleet_eta_from_actions($rec, $mv);
  if ($eta && $eta > time()) {
    $entry->{fleet_handled} = 1;
    return;
  }
  emit_debug(($eta
        ? "resending a $mv->{ship_type} to $mv->{target_name} after a passed-ETA arrival was not counted"
        : "sending a $mv->{ship_type} to $mv->{target_name}; the server says no recent arrival"));
  my $result = send_fleet_movement($entry, $mv, $ships_by_body);
  if ($result =~ /^(?:sent|simulated)$/) {
    $entry->{fleet_handled} = 1;
  }
  else {
    $entry->{completion_note} = "no $mv->{ship_type} available to resend to $mv->{target_name}";
  }
  return;
}

sub sst_sales {
  my ($holdings, $listed, $trades_active, $plan_lists) = @_;
  return if !$noaction && rpc_remaining() <= $fulfill_budget_floor;
  $current_body_name = $body_name{$sst_body_id} || $sst_body_id;
  my $listed_by_letter = {};
  $listed_by_letter->{lcot_letter($_->{class_name})} += $_->{quantity} || 0 for @$listed;
  my $sellable = sellable_copies($holdings, $listed_by_letter, $copies_keep);
  return unless keys %$sellable;
  if ($trades_active) {
    emit_debug("SST market already has an active listing; will list more after it sells");
    return;
  }
  my ($letter) = sort keys %$sellable;
  my $bld = $transporter_for{$sst_body_id} or return;
  my $sst_plans = $plan_lists->{$sst_body_id} || {};
  my ($copy) = grep {
    ($_->{plan_type} || '') =~ /^LCOT\Q$letter\E\z/i && ($_->{quantity} || 0) > 0
  } @{$sst_plans->{plans} || []};
  if (!$copy) {
    SOURCE: for my $body_id (sort keys %$plan_lists) {
      next unless $body_id != $sst_body_id;
      next if $excluded{$body_id};
      next unless $trade_for{$body_id};
      my ($source) = grep {
        ($_->{plan_type} || '') =~ /^LCOT\Q$letter\E\z/i && ($_->{quantity} || 0) > 0
      } @{$plan_lists->{$body_id}{plans} || []};
      next unless $source;
      my $ship = trade_ship_for($body_id);
      next unless $ship;
      emit_debug("hauling LCOT$letter plan copy from " . body_label($body_id) . " to "
            . body_label($sst_body_id) . " for listing");
      if ($noaction) {
        emit_debug("simulated: would push plan LCOT$letter to " . body_label($sst_body_id));
        return;
      }
      my $ok = eval {
        $client->trade_push($trade_for{$body_id}, $sst_body_id,
                            [ { type => 'plan', plan_type => $source->{plan_type}, quantity => 1 } ],
                            { ship_id => $ship->{id} });
        1;
      };
      if (my $e = Exception::Class->caught('LacunaRPCException')) {
        emit_debug("plan haul for listing: " . $e->error);
        return;
      }
      die $@ if $@;
      emit_debug("plan hauled; listing next run");
      return;
    }
    emit_debug("sellable LCOT$letter copy exists but none is on the SST anchor or haulable to it");
    return;
  }
  emit_debug("listing one LCOT$letter plan copy on the SST market at $list_at essentia");
  return if $noaction;
  my $ok = eval {
    $client->call(transporter => add_to_market => $bld,
                  [ { type => 'plan', plan_type => $copy->{plan_type}, quantity => 1 } ],
                  sprintf("%0.1f", $list_at));
    1;
  };
  if (my $e = Exception::Class->caught('LacunaRPCException')) {
    emit_debug("add_to_market: " . $e->error);
    return;
  }
  die $@ if $@;
  emit("listed LCOT$letter at $list_at essentia (1 essentia listing fee)", "sst");
  return;
}

sub summary {
  my $holdings = shift;
  $current_body_name = undef;
  my @outstanding = outstanding_letters($holdings || {}, $copies_goal);
  my %waiting = %run_tally;
  my $skipped   = delete $waiting{'skipped'}   || 0;
  my $completed = delete $waiting{'completed'} || 0;
  my $kept      = delete $waiting{'kept'}      || 0;
  my $gone      = delete $waiting{'gone'}      || 0;
  my $excluded  = delete $waiting{'excluded anchor'} || 0;
  my $waiting_total = 0;
  $waiting_total += $_ for values %waiting;
  my $total = $skipped + $completed + $waiting_total + $kept + $gone + $excluded;
  my @parts = ("$skipped skipped", "$completed completed");
  my @breakdown = map { "$waiting{$_} $_" } sort keys %waiting;
  push @parts, "$waiting_total waiting" . (@breakdown ? " (" . join(", ", @breakdown) . ")" : "");
  push @parts, "$kept kept" if $kept;
  push @parts, "$gone gone" if $gone;
  push @parts, "$excluded excluded" if $excluded;
  emit(sprintf("summary: %d missions this run: %s; rpc %d/%d; outstanding LCOT letters: %s",
               $total, join(", ", @parts), rpc_used(), $rpc_cap,
               @outstanding ? join("", @outstanding) : 'none'));
  my @records = all_records($missions_dir);
  my %by_status;
  push @{$by_status{$_->{status} || 'active'}}, $_ for @records;
  emit_debug("records by status",
             { map { $_ => scalar @{$by_status{$_}} } sort keys %by_status });
  return;
}

sub run {
  parse_args();
  return offline_report() if $noaction >= 2;
  my $done = eval { online_run(); 1 };
  if (my $e = Exception::Class->caught('LacunaRPCBudgetException')) {
    emit("rpc budget of $rpc_cap exhausted: $e", "rpc");
  }
  die $@ if $@;
  return;
}

sub offline_report {
  my @records = all_records($missions_dir);
  $current_body_name = undef;
  return emit("offline: no mission records under $missions_dir yet") unless @records;
  my %by_status;
  push @{$by_status{$_->{status} || 'active'}}, $_ for @records;
  emit(sprintf("offline report: %d records (%s)",
              scalar(@records),
              join(", ", map { "$_: " . scalar @{$by_status{$_}} } sort keys %by_status)));
  for my $rec (@records) {
    my $letter = $rec->{lcot_letter} ? " plan $rec->{lcot_letter}" : "";
    my @planets = map { $body_name{$_} || $_ } keys %{$rec->{seen_on} || {}};
    emit(sprintf("  [%s] %s (id %s)%s on %s", $rec->{status} || 'active', $rec->{name}, $rec->{id},
                 $letter, @planets ? join(", ", @planets) : 'unknown planet'));
    for my $action (@{$rec->{actions} || []}) {
      my $eta = $action->{eta} ? " eta $action->{eta}" : "";
      emit(sprintf("    %s %s%s%s", $action->{time} || '?', $action->{action},
                   defined $action->{result} ? " -> $action->{result}" : "", $eta))
        if $action->{action} =~ /^(?:send|complete|skip)\b/;
    }
  }
  return 1;
}

run() unless caller;

1;
