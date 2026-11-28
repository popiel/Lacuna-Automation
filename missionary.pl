#!/usr/bin/perl
use strict;
use warnings;

use FindBin;
BEGIN {
  @INC = (@INC, $FindBin::RealBin, "$FindBin::RealBin/local/lib/perl5");
}

use Carp;
use Client;
use Exception::Class;
use File::Path qw(make_path);
use File::Spec;
use Getopt::Long;
use JSON::XS ();
use List::Util qw(first max min sum);

autoflush STDOUT 1;
autoflush STDERR 1;

our $config_name = "config.json";
our @body_names;
our $debug    = 0;
our $noaction = 0;
our $quiet    = 0;
our $help     = 0;

our $transmute_cap = 1;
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
our %food_production_classes;
our @balancing_hours = (5, 11, 17, 23);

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

sub usage {
  print <<"END";
Usage: $0 [--body Name] [options]
  --body   / -b    Colony name (repeatable; default all colonies)
  --config         Client config file (default config.json)
  --noaction / -n  Once: simulate mutations, reads still happen.
                   Twice: fully offline, no RPC at all, report from disk.
  --debug   / -d   Print debug information (repeatable for more)
  --quiet          Suppress routine output; errors still print
  --transmute      Max 1:1 transporter transmutations per run (default 1)
  --essentia-floor Never transmute below this essentia (default auto)
  --goal           LCOT plan copies to accumulate per letter (default 9)
  --keep           LCOT copies retained before selling surplus (default 6)
  --list-at        SST ask price per surplus plan copy (default 20)
  --stored-ttl     Minutes to trust cached stored resources (default 30)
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

sub body_label {
  my $id = shift // '';
  return $id unless $id =~ /^\d+\z/;
  return $body_name{$id} || $id;
}

sub parse_args {
  GetOptions(
    "config=s"          => \$config_name,
    "body|b=s"          => \@body_names,
    "debug+"            => \$debug,
    "noaction|n+"       => \$noaction,
    "quiet"             => \$quiet,
    "help"              => \$help,
    "transmute=i"       => \$transmute_cap,
    "essentia-floor=i"  => \$essentia_floor_override,
    "goal=i"            => \$copies_goal,
    "keep=i"            => \$copies_keep,
    "list-at=i"         => \$list_at,
    "stored-ttl=i"      => \$stored_ttl,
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

  %ships_by_body = map { $_ => body_ships($_) } @body_ids;
  sync_and_report_arrivals(\@body_ids);

  my ($vended, $fresh_by_building) = vend_and_record(\@mcs);
  retire_from_lists($vended, $fresh_by_building);

  my %plan_lists = fetch_plan_lists(\@body_ids);
  my $holdings   = lcot_holdings_from_plans(\%plan_lists);
  my ($listed, $trades_active) = sst_listed_copies();
  add_listed_holdings($holdings, $listed);
  my @outstanding = outstanding_letters($holdings, $copies_goal);
  emit_debug("LCOT holdings", $holdings);

  my $needed = needed_set_from_vended($vended);
  $essentia_floor = compute_essentia_floor($needed, $essentia_floor_override || 20);

  my $prioritized = prioritized_objectives($vended);
  $prioritized_specs = $prioritized->{ships};
  my $rates = empire_resource_rates(\@body_ids);
  my @yard_ids = map { @{$_ || []} } values %yards_for;
  my $context = {
    prioritized_consumed  => $prioritized->{resources},
    prioritized_ship_specs => $prioritized->{ships},
    rates                 => $rates,
    yard_buildable        => yard_buildable_data(\@yard_ids, $rates),
  };

  my @work = classify_vended($vended, $needed, \@outstanding, $context);
  refresh_classifications($needed, \@outstanding, $context);
  skip_useless($context, @work);
  my @todo = grep { ($_->{class} eq 'lcot' || $_->{class} eq 'useful')
                   && ($_->{rec}{status} || 'active') eq 'active' } @work;
  @todo = sort { $a->{rec}{priority} <=> $b->{rec}{priority} } @todo;
  fulfill_missions(\@todo, \%plan_lists);
  manage_chains(\@body_ids);

  sst_sales($holdings, $listed, $trades_active, \%plan_lists) if $sst_body_id;
  summary($holdings);
  return;
}

sub connect_client {
  $client = Client->new(config => $config_name);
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

sub vend_and_record {
  my $mcs = shift;
  my $vended;
  my %fresh_by_building;
  for my $mc (@$mcs) {
    my $list = eval { $client->mission_list($mc->{building_id}) };
    if (my $e = Exception::Class->caught('LacunaRPCException')) {
      emit("mission list $mc->{building_id}: " . $e->error, "vend");
      next;
    }
    die $@ if $@;
    next unless $list && $list->{missions};
    my @missions = @{$list->{missions}};
    $fresh_by_building{$mc->{building_id}} = [ map { $_->{id} } @missions ];
    for my $mission (@missions) {
      my $entry = $vended->{$mission->{id}} ||= { mission => $mission, on => [] };
      push @{$entry->{on}}, { body_id => $mc->{body_id}, building_id => $mc->{building_id} };
      $entry->{rec} = record_instance($missions_dir, $mission, $mc->{body_id}, $mc->{building_id});
    }
  }
  for my $id (sort keys %$vended) {
    my $rec = $vended->{$id}{rec};
    my @planets = map { $body_name{$_->{body_id}} || $_->{body_id} } @{$vended->{$id}{on}};
    $current_body_name = $planets[0];
    write_json_file(record_path($missions_dir, $rec), $rec);
    emit("vended: $rec->{name} (id $id) [" . ($rec->{status} || 'active') . "] on "
         . join(", ", @planets));
  }
  return ($vended, \%fresh_by_building);
}

sub retire_from_lists {
  my ($vended, $fresh_by_building) = @_;
  my @records = all_records($missions_dir);
  my @retired = retire_missing_instances(\@records, $fresh_by_building, time());
  $current_body_name = undef;
  for my $rec (@retired) {
    write_json_file(record_path($missions_dir, $rec), $rec);
    emit("retired from lists: $rec->{name} (id $rec->{id}) [$rec->{status_hint}]");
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
    for my $type (keys %{$yb->{buildable}}) {
      my $entry = $yb->{buildable}{$type};
      next unless $entry->{can};
      my $d = $data{$type} ||= { buildable => 0, attributes => {}, build_time => undef };
      $d->{buildable}++;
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
    emit(sprintf("arriving: %d known with cargo, %d known, %d unknown; next %s",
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

sub needed_set_from_vended {
  my $vended = shift;
  my @lcot_parsed = lcot_objectives_from_files();
  my $cutoff = time() - $lookback_days * 86400;
  for my $entry (values %$vended) {
    my $rewards = parse_items($entry->{mission}{rewards});
    next unless grep { lcot_letter($_->{class_name}) } @{$rewards->{plans}};
    push @lcot_parsed, parse_items($entry->{mission}{objectives});
  }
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

sub skip_useless {
  my $context = shift;
  my @work = @_;
  for my $entry (@work) {
    next unless $entry->{class} eq 'useless';
    my $rec        = $entry->{rec};
    my $objectives = parse_items($entry->{mission}{objectives});
    my $rewards    = parse_items($entry->{mission}{rewards});
    next unless should_skip('useless', $rewards, $objectives, $context);
    my $on = $entry->{on}[0];
    $current_body_name = $body_name{$on->{body_id}} || $on->{body_id};
    emit("skipping useless: $rec->{name} (id $rec->{id})");
    if ($noaction) {
      record_action($rec, { action => 'skip', result => 'simulated' });
      next;
    }
    my $ok = eval { $client->mission_skip($on->{building_id}, $rec->{id}); 1 };
    if (my $e = Exception::Class->caught('LacunaRPCException')) {
      emit("skip $rec->{id}: " . $e->error, "skip");
      record_action($rec, { action => 'skip', result => 'error: ' . $e->error });
      next;
    }
    die $@ if $@;
    $rec->{status}          = 'skipped';
    $rec->{status_at}       = now_stamp();
    $rec->{status_evidence} = 'rpc:skip_mission';
    record_action($rec, { action => 'skip', result => 'ok' });
    write_json_file(record_path($missions_dir, $rec), $rec);
  }
  return;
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

sub send_fleet_movement {
  my ($entry, $mv, $ships_by_body) = @_;
  my $rec = $entry->{rec};
  my ($from_body, $ship) = nearest_body_with_docked($ships_by_body, $mv);
  unless ($ship) {
    report_missing_ship_type($mv->{ship_type}, $entry);
    return 'missing_ship';
  }
  emit("sending $mv->{ship_type} to $mv->{target_name} ($mv->{x},$mv->{y}) from $from_body");
  if ($noaction) {
    record_action($rec, {
      action => 'send', ship_type => $mv->{ship_type},
      x => $mv->{x}, y => $mv->{y}, ship_id => $ship->{id},
      result => 'simulated', eta => time() + 3600,
    });
    return 'simulated';
  }
  my $result = eval { $client->send_ship($ship->{id}, { x => $mv->{x}, y => $mv->{y} }) };
  if (my $e = Exception::Class->caught('LacunaRPCException')) {
    emit("send $mv->{ship_type} to $mv->{target_name}: " . $e->error, "send");
    record_action($rec, {
      action => 'send', ship_type => $mv->{ship_type}, x => $mv->{x}, y => $mv->{y},
      result => 'error: ' . $e->error,
    });
    return 'error';
  }
  die $@ if $@;
  my $eta = Client::parse_time($result->{ship}{date_arrives}) || (time() + 3600);
  record_action($rec, {
    action => 'send', ship_type => $mv->{ship_type}, x => $mv->{x}, y => $mv->{y},
    ship_id => $ship->{id}, result => 'ok', eta => $eta,
  });
  emit(sprintf("sent ship %d, arrives %s", $ship->{id}, Client::format_time($eta)));
  return 'sent';
}

sub report_missing_ship_type {
  my ($type, $entry) = @_;
  my $rec = $entry->{rec};
  my $buildable = 0;
  for my $body_id (keys %yards_for) {
    for my $yard_id (@{$yards_for{$body_id}}) {
      my $yb = eval { $client->yard_buildable($yard_id) };
      next unless $yb;
      $buildable = 1 if $yb->{buildable}{$type} && $yb->{buildable}{$type}{can};
    }
  }
  my $note = $buildable
    ? "no docked $type anywhere; add a 'shipbuild $type' queue line to build one"
    : "no docked $type anywhere and it is not buildable; it must come from another mission or the exchange";
  emit("$rec->{name}: $note", "blocker");
  record_action($rec, { action => 'blocker', note => $note });
  return;
}

sub anchor_stored {
  my $anchor_id = shift;
  my $entry = $client->trade_stored_resources($anchor_id, stale => $stored_ttl * 60);
  return $entry && $entry->{resources} ? $entry->{resources} : {};
}

sub category_aggregate_key {
  my $resource = shift;
  load_resource_types();
  return 'water_stored'  if $resource eq 'water';
  return 'energy_stored' if $resource eq 'energy';
  return 'waste_stored'  if $resource eq 'waste';
  return 'ore_stored'    if grep { $_ eq $resource } @ore_types;
  return 'food_stored'   if grep { $_ eq $resource } @food_types;
  return;
}

sub source_could_supply {
  my ($body_id, $resource, $quantity) = @_;
  my $key = category_aggregate_key($resource) or return 1;
  my $status = $client->estimated_body_status($body_id);
  return 1 unless $status && defined $status->{$key};
  return ($status->{$key} || 0) >= $quantity;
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

sub reserved_ship_needs {
  my %needs;
  my $specs = $prioritized_specs || {};
  for my $type (keys %$specs) {
    my ($max_qty) = sort { $b <=> $a } map { $_->{quantity} || 1 } @{$specs->{$type}};
    $needs{$type} = $max_qty if $max_qty && $max_qty > 0;
  }
  return \%needs;
}

sub reserved_ship_ids {
  my %ids;
  my $needs = reserved_ship_needs();
  for my $type (keys %$needs) {
    my @all = grep { ($_->{task} || '') eq 'Docked' && ($_->{type} || '') eq $type }
              map { @$_ } values %ships_by_body;
    next unless @all;
    @all = sort { stat_order_key($a) cmp stat_order_key($b) || ($a->{id} || 0) <=> ($b->{id} || 0) } @all;
    my $n = min($needs->{$type}, scalar @all);
    $ids{$_->{id}} = 1 for @all[0 .. $n - 1];
  }
  return \%ids;
}

sub duty_candidates {
  my $body_id = shift;
  return () if $excluded{$body_id};
  my %types = Client::trade_ship_types();
  my $port_level = max(@{$ports_for{$body_id} || [0]});
  my @docked = grep {
    ($_->{task} || '') eq 'Docked'
    && ($_->{hold_size} || 0) > 0
    && $types{$_->{type} || ''}
  } @{$ships_by_body{$body_id} || []};
  my $reserved = reserved_ship_ids();
  return grep {
    !($reserved->{$_->{id}})
    && ($_->{berth_level} || 1) <= $port_level
  } sort {
    ($b->{hold_size} || 0) * ($b->{speed} || 0) <=> ($a->{hold_size} || 0) * ($a->{speed} || 0)
  } @docked;
}

sub chain_view_percent {
  my $view = shift;
  my @chains = @{$view->{supply_chains} || []};
  return 100 unless @chains;
  my ($min) = sort { $a <=> $b } map { $_->{percent_transferred} || 0 } @chains;
  return $min;
}

sub ensure_chain_capacity {
  my ($body_id, $view) = @_;
  return $view if chain_view_percent($view) >= 100;
  my @candidates = duty_candidates($body_id);
  while (chain_view_percent($view) < 100 && @candidates) {
    my $ship = shift @candidates;
    my $ok = eval { $client->add_ship_to_supply_duty($body_id, $ship->{id}); 1 };
    if (my $e = Exception::Class->caught('LacunaRPCException')) {
      emit_debug("duty add for ship $ship->{id} failed: " . $e->error);
      next;
    }
    die $@ if $@;
    emit("added ship $ship->{id} ($ship->{type}) to supply duty on " . body_label($body_id));
    $view = $client->supply_chains($body_id);
  }
  return trim_balance_chains($body_id, $view) if chain_view_percent($view) < 100;
  return $view;
}

sub trim_balance_chains {
  my ($body_id, $view) = @_;
  my $rounds = 0;
  while ($rounds++ < 8 && chain_view_percent($view) < 100) {
    my $registry = $client->trade_chain_registry();
    my @balance = grep {
      my $reg = $registry->{chains}{$_->{id}};
      $reg && $reg->{purpose} eq 'balance' && ($_->{resource_hour} || 0) > 0
    } @{$view->{supply_chains} || []};
    last unless @balance;
    my $changed = 0;
    for my $chain (@balance) {
      my $new_rate = int(($chain->{resource_hour} || 0) / 2);
      my $result = eval {
        $client->update_supply_chain($body_id, $chain->{id},
                                     $chain->{resource_type}, $new_rate);
      };
      if (my $e = Exception::Class->caught('LacunaRPCException')) {
        emit_debug("balance trim on chain $chain->{id} failed: " . $e->error);
        next;
      }
      die $@ if $@;
      next unless $result;
      $view = $result;
      $changed = 1;
      emit("trimmed balance chain $chain->{id} to $new_rate/h for mission capacity",
           "chain");
    }
    last unless $changed;
  }
  return $view;
}

sub recycle_balance_chain {
  my ($body_id, $view) = @_;
  my $registry = $client->trade_chain_registry();
  my @balance = grep {
    my $reg = $registry->{chains}{$_->{id}};
    $reg && $reg->{purpose} eq 'balance'
  } @{$view->{supply_chains} || []};
  return unless @balance;
  my ($smallest) = sort { ($a->{resource_hour} || 0) <=> ($b->{resource_hour} || 0) } @balance;
  my $result = eval { $client->delete_supply_chain($body_id, $smallest->{id}) };
  if (my $e = Exception::Class->caught('LacunaRPCException')) {
    emit("slot recycle failed on chain $smallest->{id}: " . $e->error, "chain");
    return;
  }
  die $@ if $@;
  emit("recycled balance chain $smallest->{id} for a mission slot", "chain");
  return $result;
}

sub find_chain_in_view {
  my ($view, $target_id, $resource) = @_;
  return grep {
    (($_->{body}{id} || 0) == $target_id) && (($_->{resource_type} || '') eq $resource)
  } @{$view->{supply_chains} || []};
}

sub ensure_mission_chain {
  my ($body_id, $target_id, $resource, $rate, $mission_id) = @_;
  my $view = $client->supply_chains($body_id);
  return unless $view;
  my ($chain) = find_chain_in_view($view, $target_id, $resource);
  if ($chain) {
    if (($chain->{resource_hour} || 0) < $rate) {
      my $result = eval {
        $client->update_supply_chain($body_id, $chain->{id},
                                     $chain->{resource_type}, $rate);
      };
      if (my $e = Exception::Class->caught('LacunaRPCException')) {
        emit("chain rate update failed: " . $e->error, "chain");
        return;
      }
      die $@ if $@;
      return unless $result;
      $view = $result;
      ($chain) = grep { $_->{id} == $chain->{id} } @{$view->{supply_chains} || []};
    }
    my $registry = $client->trade_chain_registry();
    my $reg = $registry->{chains}{$chain->{id}};
    if ($reg) {
      my $changed;
      if ($reg->{purpose} eq 'balance') {
        $reg->{purpose} = 'mission';
        $reg->{missions} = [$mission_id];
        $changed = 1;
      }
      elsif (!grep { $_ == $mission_id } @{$reg->{missions} || []}) {
        push @{$reg->{missions}}, $mission_id;
        $changed = 1;
      }
      $client->trade_chain_register($chain->{id}, %$reg) if $changed;
    }
  }
  else {
    my $max = $view->{max_supply_chains} || 15;
    if (@{$view->{supply_chains} || []} >= $max) {
      my $freed = recycle_balance_chain($body_id, $view);
      return unless $freed;
      $view = $freed;
    }
    my $result = eval {
      $client->create_supply_chain($body_id, $target_id, $resource, $rate,
                                  'mission', [$mission_id]);
    };
    if (my $e = Exception::Class->caught('LacunaRPCException')) {
      emit("chain create failed: " . $e->error, "chain");
      return;
    }
    die $@ if $@;
    return unless $result;
    $view = $result;
    ($chain) = find_chain_in_view($view, $target_id, $resource);
    return unless $chain;
  }
  my $capacity_view = ensure_chain_capacity($body_id, $view);
  ($chain) = grep { $_->{id} == $chain->{id} } @{$capacity_view->{supply_chains} || []};
  return { chain => $chain, view => $capacity_view };
}

sub haul_resource {
  my ($entry, $resource, $quantity, $anchor_id, $body_ids) = @_;
  my $rec = $entry->{rec};
  my $expiry = ($rec->{first_seen_epoch} || time()) + 72 * 3600;
  my $hours = max(1, ($expiry - time()) / 3600);
  for my $body_id (@$body_ids) {
    next unless $body_id != $anchor_id;
    next if $excluded{$body_id};
    next unless $trade_for{$body_id};
    next unless source_could_supply($body_id, $resource, $quantity);
    my $entry_stored = $client->trade_stored_resources($body_id, stale => $stored_ttl * 60);
    next unless $entry_stored && $entry_stored->{resources};
    my $surplus = ($entry_stored->{resources}{$resource} || 0) - $quantity;
    next unless $surplus > 0;
    my $rate = max(1, int($quantity / $hours) + (($quantity % $hours) ? 1 : 0));
    if ($noaction) {
      emit("would chain $resource from " . body_label($body_id) . " to "
           . body_label($anchor_id) . " at $rate/h");
      record_action($rec, { action => 'chain', from => $body_id, to => $anchor_id,
                            resource => $resource, rate => $rate, result => 'simulated' });
      return 'simulated';
    }
    my $result = ensure_mission_chain($body_id, $anchor_id, $resource, $rate, $rec->{id});
    next unless $result;
    my $chain = $result->{chain};
    emit("chaining $resource from " . body_label($body_id) . " to "
         . body_label($anchor_id) . " at $chain->{resource_hour}/h"
         . " ($chain->{percent_transferred}% capacity)");
    record_action($rec, { action => 'chain', from => $body_id, to => $anchor_id,
                          resource => $resource, rate => $chain->{resource_hour},
                          percent => $chain->{percent_transferred}, result => 'ok' });
    if (($chain->{percent_transferred} || 0) < 100) {
      emit("$rec->{name}: chain at $chain->{percent_transferred}% - duty ships are"
           . " the bottleneck; consider a bigger supply ship via 'shipbuild'",
           "blocker");
      record_action($rec, { action => 'blocker',
                            note => "chain capacity $chain->{percent_transferred}%" });
    }
    if ($chain->{stalled}) {
      emit("$rec->{name}: chain stalled (source dry); auto-resumes on recovery",
           "blocker");
      record_action($rec, { action => 'blocker', note => 'chain stalled' });
    }
    return 'chained';
  }
  return '';
}

sub transmute_resource {
  my ($entry, $anchor_id, $have_res, $want_res, $quantity, $essentia) = @_;
  my $rec = $entry->{rec};
  return '' unless $anchor_id == ($sst_body_id || -1) && $transporter_for{$anchor_id};
  return '' unless $transmute_cap > 0;
  return '' if $essentia - 3 < $essentia_floor;
  my $stored = anchor_stored($anchor_id);
  return '' unless ($stored->{$have_res} || 0) > $quantity;
  emit("transmuting $quantity $have_res into $want_res on " . body_label($anchor_id)
       . " (3 essentia)");
  if ($noaction) {
    record_action($rec, { action => 'transmute', have => $have_res, want => $want_res,
                           quantity => $quantity, result => 'simulated' });
    $transmute_cap--;
    return 'simulated';
  }
  my $ok = eval {
    $client->call(transporter => trade_one_for_one =>
                  $transporter_for{$anchor_id}, $have_res, $want_res, $quantity);
    1;
  };
  if (my $e = Exception::Class->caught('LacunaRPCException')) {
    emit("transmute: " . $e->error, "transmute");
    record_action($rec, { action => 'transmute', have => $have_res, want => $want_res,
                          quantity => $quantity, result => 'error: ' . $e->error });
    return '';
  }
  die $@ if $@;
  record_action($rec, { action => 'transmute', have => $have_res, want => $want_res,
                        quantity => $quantity, result => 'ok' });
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

sub transfer_ships {
  my ($entry, $specs, $anchor_id, $ships_by_body, $body_ids) = @_;
  my $rec = $entry->{rec};
  my $would = mirror_consume($ships_by_body->{$anchor_id} || [], $specs, 'name');
  return 'ok' unless $would->{pass};
  my $have = scalar @{$would->{ids}};
  my $need = sum(map { $_->{quantity} } @{merge_specs($specs)});
  return 'ok' if $have >= $need;
  my $short  = $need - $have;
  my $free   = port_slots_free($anchor_id, $ships_by_body);
  my $slots  = max(0, min($short, $free));
  my $moved = 0;
  for my $body_id (@$body_ids) {
    last if $slots <= 0;
    next unless $body_id != $anchor_id;
    next if $excluded{$body_id};
    my @spare = grep {
      ($_->{task} || '') eq 'Docked'
    } @{$ships_by_body->{$body_id} || []};
    my $used_elsewhere = {};
    for my $spec (@$specs) {
      for my $ship (@spare) {
        last if $slots <= 0;
        next unless ship_meets_spec($ship, $spec);
        next if $used_elsewhere->{$ship->{id}};
        $used_elsewhere->{$ship->{id}} = 1;
        emit("transferring $ship->{type} $ship->{id} from " . body_label($body_id)
             . " to anchor " . body_label($anchor_id));
        if ($noaction) {
          record_action($rec, { action => 'transfer', ship_id => $ship->{id},
                                 result => 'simulated', eta => time() + 3600 });
          $moved++;
          $slots--;
          next;
        }
        my $result = eval { $client->send_ship($ship->{id}, { body_id => $anchor_id }) };
        if (my $e = Exception::Class->caught('LacunaRPCException')) {
          emit("transfer $ship->{id}: " . $e->error, "transfer");
          next;
        }
        die $@ if $@;
        my $eta = Client::parse_time($result->{ship}{date_arrives}) || (time() + 3600);
        record_action($rec, { action => 'transfer', ship_id => $ship->{id},
                              result => 'ok', eta => $eta });
        $moved++;
        $slots--;
      }
    }
  }
  return $moved ? 'transferred' : '';
}

sub report_ship_shortfall {
  my ($entry, $specs, $anchor, $ships_by_body) = @_;
  my $rec = $entry->{rec};
  my $would = mirror_consume($ships_by_body->{$anchor} || [], $specs, 'name');
  return if $would->{pass};
  for my $message (@{$would->{messages}}) {
    emit("$rec->{name}: $message", "blocker");
    record_action($rec, { action => 'blocker', note => $message });
    my ($display) = $message =~ /of (\S+) \(/;
    next unless $display;
    report_missing_ship_type(ship_type_from_display($display), $entry);
  }
  return;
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
    emit("pushing $kind cargo from " . body_label($body_id) . " to "
         . body_label($anchor_id) . " on ship $ship->{id}");
    if ($noaction) {
      record_action($rec, { action => 'push', kind => $kind, from => $body_id,
                             result => 'simulated' });
      return 'simulated';
    }
    my $result = eval {
      $client->trade_push($trade_for{$body_id}, $anchor_id, [ $item ], { ship_id => $ship->{id} });
    };
    if (my $e = Exception::Class->caught('LacunaRPCException')) {
      emit("push $kind: " . $e->error, "push");
      next;
    }
    die $@ if $@;
    my $eta = Client::parse_time(($result->{ship} || $result->{fleet} || {})->{date_arrives});
    record_action($rec, { action => 'push', kind => $kind, from => $body_id,
                           result => 'ok', eta => $eta });
    return 'pushed';
  }
  return '';
}

sub fulfill_missions {
  my ($todo, $plan_lists) = @_;
  my @body_ids = sort keys %$plan_lists;
  for my $body_id (@body_ids) {
    $ships_by_body{$body_id} = body_ships($body_id) unless $ships_by_body{$body_id};
  }
  for my $entry (@$todo) {
    my $rec      = $entry->{rec};
    my $on       = $entry->{on}[0];
    my $anchor   = $on->{body_id};
    my $building = $on->{building_id};
    $current_body_name = $body_name{$anchor} || $anchor;
    my $objectives = parse_items($entry->{mission}{objectives});
    if ($excluded{$anchor}) {
      emit("$rec->{name}: anchor $current_body_name excluded (abandoning);"
           . " record-only", "blocker");
      record_action($rec, { action => 'blocker', note => 'anchor excluded (abandoning)' });
      write_json_file(record_path($missions_dir, $rec), $rec);
      next;
    }
    emit("fulfilling $rec->{name} (id $rec->{id})");
    my $pending = 0;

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
      my $result = send_fleet_movement($entry, $mv, \%ships_by_body);
      $pending++ if $result =~ /^(?:sent|simulated|missing_ship)$/;
    }

    my $stored = anchor_stored($anchor);
    my $essentia = $client->empire_status->{essentia} || 0;
    for my $resource (sort keys %{$objectives->{resources}}) {
      my $need = $objectives->{resources}{$resource};
      next if ($stored->{$resource} || 0) >= $need;
      my $short = $need - ($stored->{$resource} || 0);
      emit("$rec->{name}: short $short $resource on " . body_label($anchor), "shortfall");
      my $result = haul_resource($entry, $resource, $short, $anchor, \@body_ids);
      $pending++ if $result;
      if (!$result && $transmute_cap > 0) {
        my ($have_res) = sort { ($stored->{$b} || 0) <=> ($stored->{$a} || 0) }
                         grep { $_ ne $resource }
                         sort keys %$stored;
        $result = transmute_resource($entry, $anchor, $have_res, $resource,
                                      $short, $essentia)
          if $have_res;
        $pending++ if $result;
      }
      if (!$result) {
        emit("$rec->{name}: cannot cover $short $resource before expiry", "blocker");
        record_action($rec, { action => 'blocker', note => "short $short $resource" });
        $pending++;
      }
    }

    my $anchor_happiness = eval { $client->body_status($anchor)->{happiness} } || 0;
    if ($objectives->{happiness} && $anchor_happiness < $objectives->{happiness}) {
      my $short = $objectives->{happiness} - $anchor_happiness;
      emit("$rec->{name}: short $short happiness on " . body_label($anchor)
           . " (not haulable)", "blocker");
      record_action($rec, { action => 'blocker', note => "short $short happiness" });
      $pending++;
    }

    if ($objectives->{essentia}) {
      if ($essentia < $objectives->{essentia}) {
        emit("$rec->{name}: short " . ($objectives->{essentia} - $essentia) . " essentia (not fabricable)",
             "blocker");
        record_action($rec, { action => 'blocker', note => "short essentia" });
        $pending++;
      }
    }

    if (@{$objectives->{ships}}) {
      my $result = transfer_ships($entry, $objectives->{ships}, $anchor, \%ships_by_body, \@body_ids);
      $pending++ if $result && $result ne 'ok';
      report_ship_shortfall($entry, $objectives->{ships}, $anchor, \%ships_by_body);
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
      emit("$rec->{name}: short $short $glyph_type glyphs", "shortfall");
      my $result = push_cargo($entry, "glyph $glyph_type", $anchor, \@body_ids, sub {
        my $body_id = shift;
        my $glyphs = eval { $client->glyph_list($body_id) };
        return unless $glyphs;
        my ($found) = grep { $_->{name} eq $glyph_type && $_->{quantity} >= $short }
                      @{$glyphs->{glyphs} || []};
        return $found ? { type => 'glyph', name => $glyph_type, quantity => $short } : undef;
      });
      if (!$result) {
        emit("$rec->{name}: no source body has $short $glyph_type glyphs", "blocker");
        record_action($rec, { action => 'blocker', note => "short $short $glyph_type glyphs" });
      }
      $pending++ if $result;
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
      emit("$rec->{name}: short $short $spec->{class_name} plans", "shortfall");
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
      if (!$result) {
        emit("$rec->{name}: no source body holds a sufficient $spec->{class_name} plan", "blocker");
        record_action($rec, { action => 'blocker', note => "short $short $spec->{class_name} plans" });
      }
      $pending++ if $result;
    }

    write_json_file(record_path($missions_dir, $rec), $rec);
    next if $pending;

    if (@{$objectives->{ships}}) {
      my $renames = protective_renames($entry, $objectives->{ships}, $anchor, \%ships_by_body);
      next unless $renames;
    }
    attempt_completion($entry, $building, $objectives, \%ships_by_body, $anchor);
  }
  return;
}

sub protective_renames {
  my ($entry, $specs, $anchor, $ships_by_body) = @_;
  my $ships = $ships_by_body->{$anchor} || [];
  my $plan = choose_rename_plan($ships, $specs);
  if ($plan->{blocked}) {
    my $rec = $entry->{rec};
    emit("$rec->{name}: cannot align ship consumption without eating keepers; deferring hand-in",
         "blocker");
    record_action($rec, { action => 'blocker', note => 'rename plans infeasible' });
    write_json_file(record_path($missions_dir, $rec), $rec);
    return 0;
  }
  return 1 if !$plan->{needed};
  my $rec = $entry->{rec};
  emit(sprintf("%s: %d renames (%s plan) before hand-in",
               $rec->{name}, $plan->{needed}, $plan->{mode}));
  for my $id (sort keys %{$plan->{renames}}) {
    my $name = $plan->{renames}{$id};
    my ($ship) = grep { ($_->{id} || 0) == $id } @$ships;
    if ($noaction) {
      record_action($rec, { action => 'rename', ship_id => $id, name => $name,
                             result => 'simulated' });
      next;
    }
    my $ok = eval { $client->name_ship($anchor, $id, $name); 1 };
    if (my $e = Exception::Class->caught('LacunaRPCException')) {
      emit("rename $id: " . $e->error, "rename");
      record_action($rec, { action => 'rename', ship_id => $id, name => $name,
                             result => 'error: ' . $e->error });
      next;
    }
    die $@ if $@;
    record_action($rec, { action => 'rename', ship_id => $id, name => $name, result => 'ok' });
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
    return;
  }
  if (@{$objectives->{ships}}) {
    my $would = mirror_consume($ships_by_body->{$anchor} || [], $objectives->{ships}, 'name');
    unless ($would->{pass}) {
      emit_debug("$rec->{name}: ship objective still short, not attempting");
      return;
    }
  }
  emit("attempting completion of $rec->{name} (id $rec->{id})");
  if ($noaction) {
    record_action($rec, { action => 'complete', result => 'simulated' });
    write_json_file(record_path($missions_dir, $rec), $rec);
    return;
  }
  my $result = eval { $client->mission_complete($building_id, $rec->{id}) };
  if (my $e = Exception::Class->caught('LacunaRPCException')) {
    my $text = $e->error;
    if ($e->code == 1013) {
      emit("$rec->{name}: not yet completable: $text", "complete");
      record_action($rec, { action => 'complete', result => "1013: $text" });
      handle_fleet_shortfall($entry, $text, $ships_by_body);
    }
    elsif ($e->code == 1002) {
      emit("$rec->{name}: gone from the server: $text", "complete");
      $rec->{status}          = 'no_longer_listed';
      $rec->{status_at}       = now_stamp();
      $rec->{status_evidence} = 'rpc:complete_mission:1002';
      $rec->{status_hint}     = 'likely_sniped_or_expired';
      record_action($rec, { action => 'complete', result => "1002: $text" });
    }
    else {
      emit("$rec->{name}: completion failed: $text", "complete");
      record_action($rec, { action => 'complete', result => $e->code . ": $text" });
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
  emit("completed: $rec->{name} (id $rec->{id})", "success");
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
  my $eta = fleet_eta_from_actions($rec, $mv);
  return unless $eta && $eta <= time();
  emit("resending a $mv->{ship_type} to $mv->{target_name} after a passed-ETA arrival was not counted",
       "complete");
  send_fleet_movement($entry, $mv, $ships_by_body);
  return;
}

sub sst_sales {
  my ($holdings, $listed, $trades_active, $plan_lists) = @_;
  $current_body_name = $body_name{$sst_body_id} || $sst_body_id;
  my $listed_by_letter = {};
  $listed_by_letter->{lcot_letter($_->{class_name})} += $_->{quantity} || 0 for @$listed;
  my $sellable = sellable_copies($holdings, $listed_by_letter, $copies_keep);
  return unless keys %$sellable;
  if ($trades_active) {
    emit("SST market already has an active listing; will list more after it sells");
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
      emit("hauling LCOT$letter plan copy from " . body_label($body_id) . " to "
           . body_label($sst_body_id) . " for listing");
      if ($noaction) {
        emit("simulated: would push plan LCOT$letter to " . body_label($sst_body_id));
        return;
      }
      my $ok = eval {
        $client->trade_push($trade_for{$body_id}, $sst_body_id,
                            [ { type => 'plan', plan_type => $source->{plan_type}, quantity => 1 } ],
                            { ship_id => $ship->{id} });
        1;
      };
      if (my $e = Exception::Class->caught('LacunaRPCException')) {
        emit("plan haul for listing: " . $e->error, "sst");
        return;
      }
      die $@ if $@;
      emit("plan hauled; listing next run");
      return;
    }
    emit("sellable LCOT$letter copy exists but none is on the SST anchor or haulable to it", "sst");
    return;
  }
  emit("listing one LCOT$letter plan copy on the SST market at $list_at essentia");
  return if $noaction;
  my $ok = eval {
    $client->call(transporter => add_to_market => $bld,
                  [ { type => 'plan', plan_type => $copy->{plan_type}, quantity => 1 } ],
                  sprintf("%0.1f", $list_at));
    1;
  };
  if (my $e = Exception::Class->caught('LacunaRPCException')) {
    emit("add_to_market: " . $e->error, "sst");
    return;
  }
  die $@ if $@;
  emit("listed LCOT$letter at $list_at essentia (1 essentia listing fee)", "success");
  return;
}

sub summary {
  my $holdings = shift;
  $current_body_name = undef;
  my @records = all_records($missions_dir);
  my %by_status;
  push @{$by_status{$_->{status} || 'active'}}, $_ for @records;
  my @outstanding = outstanding_letters($holdings || {}, $copies_goal);
  emit(sprintf("summary: %d records (%s); outstanding LCOT letters: %s",
               scalar(@records),
               join(", ", map { "$_ " . scalar @{$by_status{$_}} } sort keys %by_status),
               @outstanding ? join("", @outstanding) : 'none'));
  return;
}

sub food_production_classes {
  return %food_production_classes if %food_production_classes;
  load_resource_types();
  my %food_types = map { $_ => 1 } @food_types;
  my %growth = (
    SLUG => 1.30, SLOW => 1.35, MED => 1.40, FAST => 1.45, EXTREME => 1.50,
    GROWTH => 1.40, GROWTH_N => 1.40, GROWTH_S => 1.35, GROWTH_F => 1.45,
  );
  my $dir = File::Spec->catfile($server_lib_dir, 'Lacuna', 'DB', 'Result', 'Building', 'Food');
  return unless -d $dir;
  for my $file (glob(File::Spec->catfile($dir, '*.pm'))) {
    open(my $fh, '<', $file) or next;
    my ($name, $prod_rate, %produces, %marked);
    while (my $line = <$fh>) {
      $name //= $1 if $line =~ /use constant name\s+=>\s*'([^']+)'/;
      if ($line =~ /use constant prod_rate\s*=>\s*([A-Z_]+|\d+(?:\.\d+)?)/) {
        $prod_rate = $1 =~ /^\d/ ? $1 + 0 : $growth{$1};
      }
      if ($line =~ /push\s+\@\{\$foods\},\s*qw\(([^)]*)\)/) {
        for my $type (split ' ', $1) {
          $marked{$type} = 1 if $food_types{$type};
        }
      }
      if ($line =~ /use constant (\w+)_production\s*=>\s*([\d.]+)/) {
        $produces{$1} = $2 + 0 if $food_types{$1};
      }
    }
    close $fh;
    next unless $name;
    $prod_rate //= 1.40;
    my @types = grep { $marked{$_} && defined $produces{$_} } keys %marked;
    my %rates = map { $_ => $produces{$_} } @types;
    $food_production_classes{$name} = { prod_rate => $prod_rate, types => \%rates }
      if %rates;
  }
  return %food_production_classes;
}

sub food_type_rate {
  my ($body_id, $resource) = @_;
  my %classes = food_production_classes();
  return 0 unless %classes;
  my $buildings = eval { $client->body_buildings($body_id) };
  if (my $e = Exception::Class->caught('LacunaRPCException')) {
    return 0;
  }
  die $@ if $@;
  return 0 unless $buildings;
  my (%computed, $total);
  for my $building (values %{$buildings->{buildings} || {}}) {
    my $info = $classes{$building->{name}} || next;
    my $level = $building->{level} || next;
    next unless $level > 0;
    my $scale = $info->{prod_rate} ** ($level - 1);
    for my $type (keys %{$info->{types}}) {
      my $rate = $info->{types}{$type} * $scale;
      $computed{$type} += $rate;
      $total += $rate;
    }
  }
  return 0 unless $total > 0;
  my $status = $client->estimated_body_status($body_id);
  my $food_hour = ($status && $status->{food_hour}) || 0;
  my $factor = $food_hour > 0 ? $food_hour / $total : 1;
  return int(($computed{$resource} || 0) * $factor);
}

sub excavator_rates {
  my $body_id = shift;
  my $result = eval { $client->view_excavators($body_id) };
  if (my $e = Exception::Class->caught('LacunaRPCException')) {
    return {};
  }
  die $@ if $@;
  return {} unless $result;
  my %rates;
  for my $exc (@{$result->{excavators} || []}) {
    my $ore = $exc->{body}{ore} or next;
    if (($exc->{body}{subtype} || '') eq 'p33') {
      $ore = { map { $_ => 468.6 } keys %$ore };
    }
    $rates{$_} += $ore->{$_} for keys %$ore;
  }
  return \%rates;
}

sub balance_rate {
  my ($body_id, $resource) = @_;
  return 0 if $excluded{$body_id};
  my $status = $client->estimated_body_status($body_id);
  $status = eval { $client->body_status($body_id) } unless $status;
  if (my $e = Exception::Class->caught('LacunaRPCException')) {
    return 0;
  }
  die $@ if $@;
  return 0 unless $status;
  if ($resource eq 'water' || $resource eq 'energy' || $resource eq 'waste') {
    my $key = $resource eq 'water' ? 'water_hour' : $resource eq 'energy' ? 'energy_hour' : 'waste_hour';
    return max(0, int($status->{$key} || 0));
  }
  load_resource_types();
  if (grep { $_ eq $resource } @ore_types) {
    my $densities = $status->{ore} || {};
    my $total = sum(values %$densities);
    return 0 unless $total && $total > 0;
    my $domestic = ($densities->{$resource} || 0) * ($status->{ore_hour} || 0) / $total;
    my $excav = excavator_rates($body_id)->{$resource} || 0;
    return max(0, int($domestic + $excav));
  }
  if (grep { $_ eq $resource } @food_types) {
    return max(0, food_type_rate($body_id, $resource));
  }
  return 0;
}

sub category_for_resource {
  my $resource = shift;
  return 'water'  if $resource eq 'water';
  return 'energy' if $resource eq 'energy';
  return 'waste'  if $resource eq 'waste';
  load_resource_types();
  return 'ore'  if grep { $_ eq $resource } @ore_types;
  return 'food' if grep { $_ eq $resource } @food_types;
  return;
}

sub best_shed_target {
  my ($body_ids, $category, $skip_id) = @_;
  my ($best, $best_free);
  for my $body_id (@$body_ids) {
    next if $body_id == $skip_id || $excluded{$body_id};
    my $status = $client->estimated_body_status($body_id);
    next unless $status;
    my $cap = $status->{$category . '_capacity'} || 0;
    my $stored = $status->{$category . '_stored'} || 0;
    my $free = $cap - $stored;
    next unless $free > 0;
    if (!defined($best_free) || $free > $best_free) {
      $best = $body_id;
      $best_free = $free;
    }
  }
  return $best;
}

sub manage_chains {
  my $body_ids = shift;
  my %views;
  my $registry = $client->trade_chain_registry();
  my %seen_ids;
  for my $body_id (@$body_ids) {
    next if $excluded{$body_id};
    next unless $trade_for{$body_id};
    $current_body_name = body_label($body_id);
    my $view = $client->supply_chains($body_id) or next;
    $views{$body_id} = $view;
    my @adopted;
    for my $chain (@{$view->{supply_chains} || []}) {
      $seen_ids{$chain->{id}} = 1;
      my $reg = $registry->{chains}{$chain->{id}};
      if (!$reg) {
        $reg = $client->trade_chain_register($chain->{id}, purpose => 'balance',
          body_id => $body_id, target_id => $chain->{body}{id},
          resource => $chain->{resource_type});
        push @adopted, $chain->{id};
      }
      if ($excluded{$chain->{body}{id}}) {
        if ($noaction) {
          emit("would delete chain to excluded body " . body_label($chain->{body}{id}),
               "chain");
          next;
        }
        emit("deleting adopted chain to excluded body " . body_label($chain->{body}{id}),
             "chain");
        $client->delete_supply_chain($body_id, $chain->{id});
        $seen_ids{$chain->{id}} = 0;
        next;
      }
    }
    emit("adopted " . scalar(@adopted) . " unregistered chain(s)") if @adopted;
  }
  $current_body_name = undef;
  for my $chain_id (keys %{$registry->{chains} || {}}) {
    next if $seen_ids{$chain_id};
    $client->trade_chain_forget($chain_id);
  }
  restore_balance_chains($body_ids, \%views);
  shed_overfull_bodies($body_ids, \%views);
  my $flows = empire_balancing_pass($body_ids, \%views);
  emit("empire balancing: $flows flow(s) created") if $flows;
  return \%views;
}

sub chain_missions_done {
  my ($reg) = @_;
  return 1 unless $reg->{purpose} && $reg->{purpose} eq 'mission';
  return 1 unless $reg->{missions} && @{$reg->{missions}};
  my @records = all_records($missions_dir);
  my %status = map { ($_->{id} // -1) => ($_->{status} || 'active') } @records;
  for my $mission_id (@{$reg->{missions}}) {
    my $st = $status{$mission_id} // 'active';
    return 0 if $st eq 'active';
  }
  return 1;
}

sub restore_balance_chains {
  my ($body_ids, $views) = @_;
  my $registry = $client->trade_chain_registry();
  for my $body_id (@$body_ids) {
    my $view = $views->{$body_id} or next;
    $current_body_name = body_label($body_id);
    for my $chain (@{$view->{supply_chains} || []}) {
      my $reg = $registry->{chains}{$chain->{id}} or next;
      next unless chain_missions_done($reg);
      next if ($chain->{resource_type} || '') eq '';
      my $rate = balance_rate($body_id, $chain->{resource_type});
      my $current = $chain->{resource_hour} || 0;
      next if $current == $rate;
      next if abs($rate - $current) <= max(2, int($current * 0.10));
      if ($noaction) {
        emit("would restore chain $chain->{id} ($chain->{resource_type}) from "
             . "$current/h to balance rate $rate/h", "chain");
        next;
      }
      my $result = eval {
        $client->update_supply_chain($body_id, $chain->{id},
                                     $chain->{resource_type}, $rate);
      };
      if (my $e = Exception::Class->caught('LacunaRPCException')) {
        if ($e->code == 1002) {
          emit("chain $chain->{id} update rejected by the server; forgetting it",
               "chain");
          $client->trade_chain_forget($chain->{id});
          next;
        }
        emit("balance restore on chain $chain->{id} failed: " . $e->error, "chain");
        next;
      }
      die $@ if $@;
      emit("restored chain $chain->{id} ($chain->{resource_type}) from "
           . "$current/h to balance rate $rate/h", "chain");
    }
  }
  $current_body_name = undef;
  return;
}

sub shed_overfull_bodies {
  my ($body_ids, $views) = @_;
  for my $body_id (@$body_ids) {
    next unless $views->{$body_id};
    $current_body_name = body_label($body_id);
    my $status = $client->estimated_body_status($body_id);
    next unless $status;
    for my $category (qw(ore food water energy waste)) {
      my $cap = $status->{$category . '_capacity'} || 0;
      my $stored = $status->{$category . '_stored'} || 0;
      next unless $cap > 0 && $stored > 0.9 * $cap;
      my $excess = $stored - 0.9 * $cap;
      my $stored_entry = $client->trade_stored_resources($body_id, stale => $stored_ttl * 60);
      my $resources = $stored_entry && $stored_entry->{resources} || {};
      my @types = grep { (category_for_resource($_) || '') eq $category }
                  sort { ($resources->{$b} || 0) <=> ($resources->{$a} || 0) }
                  keys %$resources;
      my $target = best_shed_target($body_ids, $category, $body_id) or next;
      for my $type (@types) {
        last if $excess <= 0;
        my $have = $resources->{$type} || 0;
        next unless $have > 0;
        my $share = int(min($have, $excess));
        my $rate = max(1, int($share / 24) + (($share % 24) ? 1 : 0));
        if ($noaction) {
          emit("would shed $share $type to " . body_label($target)
               . " at $rate/h", "chain");
          $excess -= $share;
          next;
        }
        my ($chain) = find_chain_in_view($views->{$body_id}, $target, $type);
        my $reg = $chain ? $client->trade_chain_registry()->{chains}{$chain->{id}} : undef;
        if ($chain && $reg && $reg->{purpose} eq 'mission') {
          $excess -= min($share, $have);
          next;
        }
        if ($chain) {
          if (($chain->{resource_hour} || 0) < $rate) {
            my $result = eval {
              $client->update_supply_chain($body_id, $chain->{id},
                                           $chain->{resource_type}, $rate);
            };
            if (my $e = Exception::Class->caught('LacunaRPCException')) {
              emit("shed raise for $type failed: " . $e->error, "chain");
              last;
            }
            die $@ if $@;
            $views->{$body_id} = $result if $result;
            emit("raised shed chain for $type to $rate/h", "chain");
          }
        }
        else {
          my $view = $views->{$body_id};
          if (@{$view->{supply_chains} || []} >= ($view->{max_supply_chains} || 15)) {
            my $freed = recycle_balance_chain($body_id, $view);
            last unless $freed;
            $views->{$body_id} = $freed;
          }
          my $result = eval {
            $client->create_supply_chain($body_id, $target, $type, $rate,
                                        'balance', []);
          };
          if (my $e = Exception::Class->caught('LacunaRPCException')) {
            emit("shed chain create for $type failed: " . $e->error, "chain");
            last;
          }
          die $@ if $@;
          next unless $result;
          $views->{$body_id} = $result;
          emit("created shed chain for $type to " . body_label($target)
               . " at $rate/h", "chain");
        }
        $excess -= $share;
      }
      emit("still over 90% $category capacity after shedding", "chain")
        if $excess > 0;
    }
  }
  $current_body_name = undef;
  return;
}

sub balancing_hour {
  my $hour = (localtime())[2];
  return grep { $hour == $_ } @balancing_hours;
}

sub net_generation {
  my ($body_ids, $views) = @_;
  load_resource_types();
  my @types = (@ore_types, @food_types, qw(water energy));
  my (%prod, %net);
  for my $body_id (@$body_ids) {
    next if $excluded{$body_id};
    for my $type (@types) {
      my $rate = balance_rate($body_id, $type);
      $prod{$type}{$body_id} = $rate;
      $net{$body_id}{$type} += $rate;
    }
  }
  for my $body_id (keys %$views) {
    for my $chain (@{$views->{$body_id}{supply_chains} || []}) {
      my $type = $chain->{resource_type} || '';
      next unless $type;
      my $eff = ($chain->{resource_hour} || 0) * (($chain->{percent_transferred} || 0) / 100);
      $net{$body_id}{$type} -= $eff;
      $net{$chain->{body}{id}}{$type} += $eff;
    }
  }
  return (\%prod, \%net);
}

sub empire_balancing_pass {
  my ($body_ids, $views) = @_;
  return 0 unless balancing_hour();
  my ($prod, $net) = net_generation($body_ids, $views);
  my %spread;
  for my $type (keys %$prod) {
    my @rates = values %{$prod->{$type}};
    next unless @rates >= 2;
    my ($min, $max) = (min(@rates), max(@rates));
    $spread{$type} = $max - $min;
  }
  my @ranked = sort { ($spread{$b} || 0) <=> ($spread{$a} || 0) }
               grep { ($spread{$_} || 0) > 0 } keys %spread;
  my %has_flow;
  my $registry = $client->trade_chain_registry();
  for my $body_id (keys %$views) {
    for my $chain (@{$views->{$body_id}{supply_chains} || []}) {
      $has_flow{$chain->{resource_type} || ''}{"$body_id>" . $chain->{body}{id}} = 1;
    }
  }
  my %stored;
  for my $body_id (@$body_ids) {
    next if $excluded{$body_id};
    my $entry = $client->trade_stored_resources($body_id, stale => $stored_ttl * 60);
    $stored{$body_id} = $entry && $entry->{resources} || {};
  }
  my $flows = 0;
  for my $type (@ranked) {
    last if $flows >= 5;
    my @bodies = grep { !$excluded{$_} } keys %{$prod->{$type}};
    next unless @bodies >= 2;
    my ($source) = sort { ($net->{$b}{$type} || 0) <=> ($net->{$a}{$type} || 0) } @bodies;
    my ($target) = sort { ($net->{$a}{$type} || 0) <=> ($net->{$b}{$type} || 0) } @bodies;
    next unless defined($source) && defined($target) && $source != $target;
    my $source_net = $net->{$source}{$type} || 0;
    my $target_net = $net->{$target}{$type} || 0;
    next unless $source_net > 0;
    my $delta = $source_net - $target_net;
    next unless $delta > 0;
    my $tstatus = $client->estimated_body_status($target);
    my $cat = category_for_resource($type) or next;
    next if $tstatus && ($tstatus->{$cat . '_stored'} || 0) > 0.9 * ($tstatus->{$cat . '_capacity'} || 0);
    next if $has_flow{$type}{"$target>$source"};
    next if $has_flow{$type}{"$source>$target"};
    my ($existing) = find_chain_in_view($views->{$source} || {supply_chains => []}, $target, $type);
    next if $existing && ($registry->{chains}{$existing->{id}} || {})->{purpose} eq 'mission';
    my $rate = max(1, int($delta / 2) + (($delta % 2) ? 1 : 0));
    if ($noaction) {
      emit("would balance $type: " . body_label($source) . " -> "
           . body_label($target) . " at $rate/h (delta $delta/h)", "chain");
      last;
    }
    my $view = $views->{$source} || { supply_chains => [], max_supply_chains => 15 };
    if (@{$view->{supply_chains} || []} >= ($view->{max_supply_chains} || 15)) {
      my $freed = recycle_balance_chain($source, $view);
      next unless $freed;
      $view = $freed;
      $views->{$source} = $view;
    }
    my $result = eval {
      $client->create_supply_chain($source, $target, $type, $rate, 'balance', []);
    };
    if (my $e = Exception::Class->caught('LacunaRPCException')) {
      emit("balancing flow for $type failed: " . $e->error, "chain");
      next;
    }
    die $@ if $@;
    next unless $result;
    $views->{$source} = $result;
    $has_flow{$type}{"$source>$target"} = 1;
    $flows++;
    emit("balanced $type: " . body_label($source) . " -> " . body_label($target)
         . " at $rate/h (delta $delta/h)", "chain");
    my $capacity_view = ensure_chain_capacity($source, $result);
    $views->{$source} = $capacity_view;
  }
  return $flows;
}

sub run {
  parse_args();
  return offline_report() if $noaction >= 2;
  online_run();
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
