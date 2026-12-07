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
use List::Util ();

autoflush STDOUT 1;
autoflush STDERR 1;

# ---------------------------------------------------------------------------
# cargomaster.pl - empire resource balancing via supply chains.
# Spec: specs/cargomaster.md.
#
# All logic lives on the Cargomaster class; an instance receives its
# Client, output wrapper, and parsed CLI arguments via the constructor,
# so tests inject fakes and no state leaks between them.  Only the
# constant lookup tables are package globals.
# ---------------------------------------------------------------------------

package Cargomaster;

use List::Util qw(min max sum);

# Building name -> food types produced.  The constant lookup table from
# show_foods.pl; a producer's food_hour splits evenly across its types.
our %FOOD_BUILDING_TYPES = (
  "Planetary Command Center",  ["algae"],
  "Malcud Fungus Farm",        ["fungus"],
  "Malcud Burger Packer",      ["burger"],
  "Algae Cropper",             ["algae"],
  "Algae Syrup Bottler",       ["syrup"],
  "Amalgus Bean Plantation",   ["bean"],
  "Amalgus Bean Soup Cannery", ["soup"],
  "Potato Patch",              ["potato"],
  "Potato Pancake Factory",    ["pancake"],
  "Denton Root Patch",         ["root"],
  "Denton Root Chip Frier",    ["chip"],
  "Corn Plantation",           ["corn"],
  "Corn Meal Grinder",         ["meal"],
  "Wheat Farm",                ["wheat"],
  "Bread Bakery",              ["bread"],
  "Beeldeban Herder",          ["beetle"],
  "Beeldeban Protein Shake Factory", ["shake"],
  "Apple Orchard",             ["apple"],
  "Apple Cider Bottler",       ["cider"],
  "Lapis Orchard",             ["lapis"],
  "Lapis Pie Bakery",          ["pie"],
  "Dairy Farm",                ["milk"],
  "Cheese Maker",              ["cheese"],
  "Algae Pond",                ["algae"],
  "Malcud Field",              ["fungus"],
  "Beeldeban Nest",            ["beetle"],
  "Lapis Forest",              ["lapis"],
  "Denton Brambles",           ["root"],
  "Amalgus Meadow",            ["bean"],
  "Lost City of Tyleon (A)",   [qw(burger syrup soup chip shake pie)],
);

# The universe of food type names (values of the producer table) - used
# to classify chain resource types without a body scan.
my %FOOD_TYPES = map { $_ => 1 } map { @$_ } values %FOOD_BUILDING_TYPES;

# Building urls whose output is instance-dynamic rather than a class
# constant: the Ore Ministry's production depends on its mining
# platforms and ships, and the Lost City of Tyleon parts produce at
# the set's minimum effective level - zero while the set is
# incomplete (the server applies that gate in LCOTa's
# effective_level override, so every stats response already
# carries it; no min-level computation happens client-side).  They
# are always stat-scanned: a per-type verdict learned from one
# instance must never skip another.
our %ALWAYS_SCAN_URLS = (
  "/oreministry" => 1,
  "/lcota" => 1,
  "/lcotb" => 1,
  "/lcotc" => 1,
  "/lcotd" => 1,
  "/lcote" => 1,
  "/lcotf" => 1,
  "/lcotg" => 1,
  "/lcoth" => 1,
  "/lcoti" => 1,
);

# Chain listing order for --show-chains: within one target's group the
# categories sort food first, then ore, then water/energy/waste.
our %CHAIN_CATEGORY_RANK = (
  food   => 0,
  ore    => 1,
  water  => 2,
  energy => 3,
  waste  => 4,
);

sub new {
  my ($class, %args) = @_;
  my $cli = $args{args} || {};
  Carp::croak("Cargomaster->new requires a client") unless $args{client};
  Carp::croak("Cargomaster->new requires an output wrapper") unless $args{out};
  my $self = bless {
    client       => $args{client},
    out          => $args{out},
    update       => ($cli->{update} || 0) + 0,
    show_chains  => ($cli->{show_chains} || 0) + 0,
    bodies       => $cli->{bodies}  || [],
    exclude      => $cli->{exclude} || [],
    excluded     => {},
    planets      => {},
    body         => {},
    views        => {},
    desired      => {},
    type_category => {},
  }, $class;
  return $self;
}

sub run {
  my $self = shift;
  my $body_ids = $self->resolve_bodies;
  return unless $body_ids;
  $self->scan_bodies($body_ids);
  $self->report;
  $self->report_chains if $self->{show_chains};
  $self->{desired} = $self->build_desired;
  $self->mutation_pass($self->{desired}) if $self->{update} > 0;
  return $self->{desired};
}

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
    for my $name (@{ $self->{bodies} }) {
      my $id = eval { $self->{client}->match_planet($name) };
      if (my $e = Exception::Class->caught('LacunaRPCException')) {
        $self->{out}->emit("$name: " . $e->text);
        next;
      }
      die $@ if $@;
      push @ids, $id if $id;
    }
  }
  else {
    @ids = sort keys %$planets;
  }
  for my $name (@{ $self->{exclude} }) {
    my $id = eval { $self->{client}->match_planet($name) };
    if (my $e = Exception::Class->caught('LacunaRPCException')) {
      $self->{out}->emit("exclude $name: no longer exists; ignoring");
      next;
    }
    die $@ if $@;
    next unless $id;
    $self->{excluded}{$id} = 1;
    $self->{out}->emit("excluding " . ($planets->{$id} || $id) . " from balancing");
  }
  unless (@ids) {
    $self->{out}->emit("no usable bodies");
    return;
  }
  return \@ids;
}

sub scan_bodies {
  my ($self, $body_ids) = @_;
  for my $body_id (@$body_ids) {
    my $buildings = $self->{client}->body_buildings($body_id);
    my ($trade) = $self->{client}->find_building($body_id, "Trade Ministry");
    my $status = $self->{client}->estimated_body_status($body_id);
    unless ($status) {
      my $result = eval { $self->{client}->body_status($body_id) };
      if (my $e = Exception::Class->caught('LacunaRPCException')) {
        $self->{out}->emit(($self->{planets}{$body_id} || $body_id)
                           . ": status unavailable: " . $e->text);
      }
      else {
        die $@ if $@;
        $status = $result;
      }
    }
    if ($trade) {
      my $view = $self->{client}->supply_chains($body_id);
      $self->{views}{$body_id} = $view if $view;
    }
    $self->{body}{$body_id} = {
      body_id   => $body_id,
      name      => $self->{planets}{$body_id} || $body_id,
      trade_id  => $trade ? $trade->{id} : undef,
      status    => $status,
      buildings => $buildings,
    };
  }
  $self->compute_chain_flows;
  for my $body_id (@$body_ids) {
    my $data = $self->{body}{$body_id};
    $self->native_rates($data);
    $self->{type_category}{$_} = $data->{category}{$_} for keys %{ $data->{category} };
  }
  return;
}

# The body summary's *_hour fields are net of chain flows (the server
# folds chains into the per-type production table at both ends).
# Stalled chains are excluded here the way the server's recalc
# excludes them, and percent_transferred is a duty-ship capacity
# ratio that may exceed 100 - the effective shift never exceeds the
# chain's own rate.
sub compute_chain_flows {
  my $self = shift;
  for my $data (values %{ $self->{body} }) {
    $data->{flow} = { out => {}, in => {}, raw_out => {}, raw_in => {} };
  }
  for my $source_id (keys %{ $self->{views} }) {
    my $source = $self->{body}{$source_id} or next;
    for my $chain (@{ $self->{views}{$source_id}{supply_chains} || [] }) {
      next if $chain->{stalled};
      my $type = $chain->{resource_type};
      next unless defined $type && length $type;
      my $rate = $chain->{resource_hour} || 0;
      my $pct = $chain->{percent_transferred};
      $pct = 100 unless defined $pct;
      $pct = 100 if $pct > 100;
      my $effective = $rate * ($pct / 100);
      $source->{flow}{out}{$type}     += $effective;
      $source->{flow}{raw_out}{$type} += $rate;
      my $cat = ($type =~ /^(?:water|energy|waste)\z/) ? $type
              : ($FOOD_TYPES{$type} ? 'food' : 'ore');
      $self->{type_category}{$type} = $cat;
      my $target_id = $chain->{body}{id};
      next unless defined $target_id;
      my $target = $self->{body}{$target_id} or next;
      $target->{flow}{in}{$type}     += $effective;
      $target->{flow}{raw_in}{$type} += $rate;
    }
  }
  return;
}

# The three-stage model of specs/cargomaster_math_fix.md, mirroring
# the server tick: native is local production (step 1), chains adds
# the chain credits and debits (step 3), and net subtracts local
# consumption drawn proportionally to each type's positive post-chain
# entry (step 4).  The all-in summary reconciles: sum(net) over a
# food/ore category equals the summary's *_hour.
sub native_rates {
  my ($self, $data) = @_;
  my $status = $data->{status};
  my $flow = $data->{flow};
  my (%native, %chains, %net, %category);

  # The single-type categories net their consumption per building,
  # so the summary is both the after-chain and after-consumption
  # figure; adding the net chain flow back isolates local production.
  for my $cat (qw(water energy waste)) {
    my $summary = ($status && $status->{"${cat}_hour"}) || 0;
    $native{$cat} = $summary + ($flow->{out}{$cat} || 0) - ($flow->{in}{$cat} || 0);
    $chains{$cat} = $summary;
    $net{$cat} = $summary;
    $category{$cat} = $cat;
  }

  # Step 1: local per-type production from the producer buildings.
  # The stats response already reflects the server's own gating -
  # effective_level caps at university level + 1 and, for the LCOT
  # parts, at the set's minimum part level - so the instance's own
  # level is the only argument needed.
  my $rows = ($data->{buildings} && $data->{buildings}{buildings}) || {};

  my %food_share;
  my $food_gross = 0;
  my $ore_gross = 0;
  for my $id (keys %$rows) {
    my $row = $rows->{$id};
    my $level = $row->{level} || next;
    next unless $level > 0;
    my $url = $row->{url};
    if ($url && !$ALWAYS_SCAN_URLS{$url}) {
      my $verdict = $self->{client}->building_type_verdict($url);
      next if $verdict && !($verdict->{food} || $verdict->{ore});
    }
    my $stats = $self->{client}->building_stats_for_level($url, $id, $level);
    my $sb = $stats && $stats->{building} or next;
    $self->{client}->record_building_type_verdict($url, $sb);
    my $food_rate = $sb->{food_hour} || 0;
    if ($food_rate > 0) {
      my $types = $FOOD_BUILDING_TYPES{ $row->{name} };
      if ($types && @$types) {
        $food_gross += $food_rate;
        $food_share{$_} += $food_rate / @$types for @$types;
        $category{$_} = 'food' for @$types;
      }
    }
    my $ore_rate = $sb->{ore_hour} || 0;
    $ore_gross += $ore_rate if $ore_rate > 0;
  }

  # Excavator streams are local per-type ore production.
  my $excav = $self->excavator_rates($data->{body_id});
  my $excav_total = sum(values %$excav) || 0;

  # Ore per type: the gross split by body densities - the server's
  # own per-type distribution - plus the excavator streams.
  my $densities = ($status && $status->{ore}) || {};
  my $density_total = sum(values %$densities);
  my %g_ore;
  if ($density_total) {
    for my $type (keys %$densities) {
      $g_ore{$type} = $ore_gross * ($densities->{$type} || 0) / $density_total;
      $category{$type} = 'ore';
    }
  }
  for my $type (keys %$excav) {
    $g_ore{$type} += $excav->{$type};
    $category{$type} = 'ore';
  }
  for my $type (keys %food_share) {
    $native{$type} = $food_share{$type};
    $category{$type} = 'food';
  }
  for my $type (keys %g_ore) {
    $native{$type} += $g_ore{$type};
  }

  # Step 3: chain credits and debits per type, including types that
  # exist only as chain endpoints.
  my %types;
  $types{$_} = 1 for keys %native;
  $types{$_} = 1 for keys %{ $flow->{out} }, keys %{ $flow->{in} };
  for my $type (keys %types) {
    next if $type =~ /^(?:water|energy|waste)\z/;
    $chains{$type} = ($native{$type} || 0)
                   - ($flow->{out}{$type} || 0) + ($flow->{in}{$type} || 0);
    if (!defined $category{$type} && defined $self->{type_category}{$type}) {
      $category{$type} = $self->{type_category}{$type};
    }
  }

  # Step 4: local consumption derived from the all-in summary
  # (C = G - F - S, whatever production the per-type model cannot
  # see is absorbed here), drawn proportionally to each type's
  # positive post-chain entry.
  my $food_flow = 0;
  my $ore_flow = 0;
  for my $type (keys %{ $flow->{out} }, keys %{ $flow->{in} }) {
    next if $type =~ /^(?:water|energy|waste)\z/;
    my $delta = ($flow->{out}{$type} || 0) - ($flow->{in}{$type} || 0);
    if ($FOOD_TYPES{$type}) { $food_flow += $delta }
    else                    { $ore_flow  += $delta }
  }
  my %consumption;
  my $food_summary = $status ? $status->{food_hour} : undef;
  my $ore_summary  = $status ? $status->{ore_hour}  : undef;
  $consumption{food} = $food_gross - $food_flow - $food_summary if defined $food_summary;
  $consumption{ore}  = ($ore_gross + $excav_total) - $ore_flow - $ore_summary
    if defined $ore_summary;

  my (%pool, %raw_net, %raw_pool);
  for my $type (keys %types) {
    $raw_net{$type} = ($native{$type} || 0)
                    - ($flow->{raw_out}{$type} || 0) + ($flow->{raw_in}{$type} || 0);
    next unless ($category{$type} || '') =~ /^(?:food|ore)\z/;
    $pool{$category{$type}} += $chains{$type} if ($chains{$type} || 0) > 0;
  }
  for my $type (keys %types) {
    next unless ($category{$type} || '') =~ /^(?:food|ore)\z/;
    my $cat = $category{$type};
    my $entry = ($chains{$type} || 0) > 0 ? $chains{$type} : 0;
    my $share = ($pool{$cat} || 0) ? ($entry / $pool{$cat}) : 0;
    $net{$type} = ($chains{$type} || 0) - ($consumption{$cat} || 0) * $share;
  }
  for my $type (keys %raw_net) {
    next unless ($category{$type} || '') =~ /^(?:food|ore)\z/;
    $raw_pool{$category{$type}} += $raw_net{$type} if $raw_net{$type} > 0;
  }

  $data->{native}      = \%native;
  $data->{chains}      = \%chains;
  $data->{net}         = \%net;
  $data->{category}    = \%category;
  $data->{raw_net}     = \%raw_net;
  $data->{raw_pool}    = \%raw_pool;
  $data->{consumption} = \%consumption;
  return;
}

sub excavator_rates {
  my ($self, $body_id) = @_;
  my $result = eval { $self->{client}->view_excavators($body_id) };
  if (my $e = Exception::Class->caught('LacunaRPCException')) {
    $self->{out}->emit_debug("excavators unavailable for $body_id: " . $e->text);
    return {};
  }
  die $@ if $@;
  return {} unless $result;
  my %rates;
  for my $exc (@{ $result->{excavators} || [] }) {
    my $ore = $exc->{body}{ore} or next;
    if (($exc->{body}{subtype} || '') eq 'p33') {
      $ore = { map { $_ => 468.6 } keys %$ore };
    }
    $rates{$_} += $ore->{$_} for keys %$ore;
  }
  return \%rates;
}

sub report {
  my $self = shift;
  my @ids = sort {
    ($self->{body}{$a}{name} || $a) cmp ($self->{body}{$b}{name} || $b)
  } keys %{ $self->{body} };
  for my $body_id (@ids) {
    my $data = $self->{body}{$body_id};
    $self->{out}->emit("$data->{name}:");
    my $type_width = $self->type_label_width($data);
    for my $cat (qw(water energy waste ore food)) {
      if ($cat =~ /^(?:water|energy|waste)\z/) {
        $self->{out}->emit($self->format_line("  $cat",
          $data->{native}{$cat} || 0, $data->{chains}{$cat} || 0, $data->{net}{$cat} || 0));
        next;
      }
      my @types = sort grep {
        ($data->{category}{$_} || '') eq $cat
      } keys %{ $data->{net} };
      my ($native_sum, $chains_sum, $net_sum) = (0, 0, 0);
      my @lines;
      for my $type (@types) {
        my $native = $data->{native}{$type} || 0;
        my $chains = $data->{chains}{$type} || 0;
        my $net    = $data->{net}{$type} || 0;
        $native_sum += $native;
        $chains_sum += $chains;
        $net_sum    += $net;
        next unless $native || $chains || $net;
        push @lines, $self->format_type_line($type, $native, $chains, $net, $type_width);
      }
      $self->{out}->emit($self->format_line("  $cat", $native_sum, $chains_sum, $net_sum));
      $self->{out}->emit($_) for @lines;
    }
  }
  return;
}

sub format_line {
  my ($self, $label, $native, $chains, $net) = @_;
  return sprintf("%-9s native %7.0f/h, chains %7.0f/h, net %7.0f/h",
                 "$label:", $native, $chains, $net);
}

sub format_type_line {
  my ($self, $type, $native, $chains, $net, $width) = @_;
  return sprintf("    %-*s native %7.0f/h, chains %7.0f/h, net %7.0f/h",
                  $width, "$type:", $native, $chains, $net);
}

sub type_label_width {
  my ($self, $data) = @_;
  my $width = 0;
  for my $type (keys %{ $data->{net} }) {
    next unless ($data->{category}{$type} || '') =~ /^(?:ore|food)\z/;
    next unless (($data->{native}{$type} || 0) || ($data->{chains}{$type} || 0)
                 || ($data->{net}{$type} || 0));
    my $len = length("$type:");
    $width = $len if $len > $width;
  }
  return $width || 1;
}

sub report_chains {
  my $self = shift;
  my @ids = sort {
    ($self->{body}{$a}{name} || $a) cmp ($self->{body}{$b}{name} || $b)
  } keys %{ $self->{body} };
  for my $body_id (@ids) {
    my $data = $self->{body}{$body_id};
    my $view = $self->{views}{$body_id};
    unless ($view) {
      $self->{out}->emit("$data->{name}: no chains (no Trade Ministry)");
      next;
    }
    my @chains = @{ $view->{supply_chains} || [] };
    unless (@chains) {
      $self->{out}->emit("$data->{name}: no chains");
      next;
    }
    my $pct = max(map { ($_->{percent_transferred} || 0) } @chains);
    my $capacity = $pct > 100 ? sprintf(" (capacity %d%%)", $pct) : "";
    my $max = $view->{max_supply_chains} || 15;
    $self->{out}->emit(sprintf("%s: fulfillment %d%%%s (%d of %d slots)",
                               $data->{name}, min($pct, 100), $capacity,
                               scalar @chains, $max));
    $self->{out}->emit($_) for $self->format_chain_lines(\@chains);
  }
  return;
}

# The body's outgoing chains as aligned rows: grouped by target name,
# then by resource category (food, ore, water, energy, waste), then by
# type, with chain id as the hidden tie-breaker.  Resource, target, and
# rate pad to the body's widest values so the columns line up.
sub format_chain_lines {
  my ($self, $chains) = @_;
  my %rank = %CHAIN_CATEGORY_RANK;
  my @sorted = map { $_->[1] }
    sort {
      $a->[0] cmp $b->[0] || $a->[2] <=> $b->[2]
        || $a->[3] cmp $b->[3] || $a->[4] <=> $b->[4]
    }
    map {
      my $type = $_->{resource_type} || '';
      my $cat = $self->{type_category}{$type} || 'ore';
      my $target = $_->{body} || {};
      [ ($target->{name} || $target->{id} || 0) . "",
        $_,
        $rank{$cat} // $rank{ore},
        $type,
        $_->{id} || 0 ];
    } @$chains;
  my ($res_w, $tgt_w, $rate_w) = (0, 0, 0);
  for my $chain (@sorted) {
    my $target = $chain->{body} || {};
    my $res_len = length($chain->{resource_type} || '');
    my $tgt_len = length("" . ($target->{name} || $target->{id} || 0));
    my $rate_len = length("" . ($chain->{resource_hour} || 0));
    $res_w = $res_len if $res_len > $res_w;
    $tgt_w = $tgt_len if $tgt_len > $tgt_w;
    $rate_w = $rate_len if $rate_len > $rate_w;
  }
  return map {
    my $target = $_->{body} || {};
    sprintf("  %-*s -> %-*s at %*d/h%s",
            $res_w, ($_->{resource_type} || ''),
            $tgt_w, ("" . ($target->{name} || $target->{id} || 0)),
            $rate_w, ($_->{resource_hour} || 0),
            ($_->{stalled} ? ", stalled" : ""));
  } @sorted;
}

# ---------------------------------------------------------------------------
# Desired-set planning.  Per resource type the plan equalizes the
# balancing-eligible bodies' net columns toward one common level
# (floored at zero): every shippable body above the level ships its
# excess (its quota), every receivable body below it receives its
# shortfall - straight-line chains only, one per source/target/type
# pair.  Capped supply is shared proportionally so all deficits
# converge on the common level together, and every rate is a
# multiple of 100/h (sub-quanta spreads are noise, not work).
#
# Guards are reckoned on raw (full-rate, percent-ignored) flows per
# specs/cargomaster_math_fix.md.  The plan only moves a body's net
# toward the level and the level never drops below zero, so no
# planned chain can push a source below zero; belt-and-braces, each
# source's total planned outflow adjustment per type never exceeds
# the type's raw entry, and for food/ore the category headroom
# budget (positive raw pool minus derived consumption, shared
# across every type of the category on that source) bounds the total
# pool decrease - several food types shipping together cannot jointly
# overdraw the pool the way independent per-type brackets could.
# ---------------------------------------------------------------------------

sub build_desired {
  my $self = shift;
  my %desired;
  my @ids = grep { !$self->{excluded}{$_} } keys %{ $self->{body} };
  return \%desired unless @ids >= 2;
  $self->init_plan_state(\@ids);
  $self->plan_type(\%desired, $_, \@ids)
    for sort keys %{ $self->{type_category} };
  $self->fit_slots(\%desired);
  return \%desired;
}

# Per-run planning bookkeeping: the incremental effect of every
# planned pair on each body's raw flows (adj_out/adj_in per type),
# and the per-category pool headroom a source may still ship against.
# Negative headroom means the body's own pool cannot cover its
# consumption, so it ships nothing in that category (deficit source).
sub init_plan_state {
  my ($self, $ids) = @_;
  my ($budget, $no_source) = ({}, {});
  for my $id (@$ids) {
    my $data = $self->{body}{$id};
    for my $cat (qw(food ore)) {
      my $head = ($data->{raw_pool}{$cat} || 0) - ($data->{consumption}{$cat} || 0);
      $budget->{$id}{$cat} = $head;
      $no_source->{$id}{$cat} = 1 if $head < 0;
    }
  }
  $self->{plan} = {
    ids       => $ids,
    adj_out   => {},   # per body, per type: planned outflow change
    adj_in    => {},   # per body, per type: planned inflow change
    budget    => $budget,
    no_source => $no_source,
    current   => {},   # pair key -> scan-time chain rate (0 for stalled)
  };
  return;
}

# The scan-time rate a (source, target, type) pair currently moves.
# Stalled chains move nothing - the scan model already excludes
# them - so they count as no current flow; the mutation pass still
# finds and updates the underlying chain itself.
sub pair_current {
  my ($self, $source, $target, $type) = @_;
  my $key = "$source|$target|$type";
  my $cache = $self->{plan}{current};
  return $cache->{$key} if exists $cache->{$key};
  my $current = 0;
  my $view = $self->{views}{$source};
  if ($view) {
    my ($chain) = $self->find_chain_in_view($view, $target, $type);
    if ($chain && !$chain->{stalled}) {
      $current = $chain->{resource_hour} || 0;
    }
  }
  return $cache->{$key} = $current;
}

# The common net level every participant converges on: the total net
# above the level among shippable bodies equals the total net below
# it among receivable ones.  f(level) = supply - demand is
# continuous, piecewise linear and non-increasing, and f(0) >= 0
# always, so the root is 0 itself or lies between the bodies' nets
# (the breakpoints).  The level never drops below zero: a category in
# overall deficit tops its targets up part way rather than dragging
# anyone toward a negative end state.
sub equalization_level {
  my ($self, $net, $src_ok, $tgt_ok, $ids) = @_;
  my $f = sub {
    my ($level) = @_;
    my ($supply, $demand) = (0, 0);
    for my $id (@$ids) {
      my $n = $net->{$id} || 0;
      $supply += $n - $level if $src_ok->{$id} && $n > $level;
      $demand += $level - $n if $tgt_ok->{$id} && $n < $level;
    }
    return $supply - $demand;
  };
  my $f0 = $f->(0);
  return 0 if $f0 <= 0;
  my @breaks = sort { $a <=> $b } grep { $_ > 0 } map { $net->{$_} || 0 } @$ids;
  my ($px, $pf) = (0, $f0);
  for my $x (@breaks) {
    next if $x == $px;
    my $fx = $f->($x);
    if ($fx <= 0) {
      my $slope = ($fx - $pf) / ($x - $px);
      return $slope < 0 ? $px - $pf / $slope : $x;
    }
    ($px, $pf) = ($x, $fx);
  }
  return $breaks[-1];
}

# One resource type's slice of the desired set: the level, the
# per-source allowances, and the greedy source-to-target walk
# (most-negative target first, the largest allowance carrying the
# load), one chain per (source, target, type) pair.
sub plan_type {
  my ($self, $desired, $type, $ids) = @_;
  my $cat = $self->{type_category}{$type};
  return unless defined $cat;
  my $plan = $self->{plan};
  my (%net, %src_ok, %tgt_ok);
  for my $id (@$ids) {
    my $data = $self->{body}{$id};
    my $tst = $data->{status};
    # Bodies above 90% of the category's storage never receive (they
    # may still ship); a Trade Ministry is required to ship, never
    # to receive.
    my $full = $tst && (($tst->{"${cat}_stored"} || 0) > 0.9 * ($tst->{"${cat}_capacity"} || 0));
    $net{$id} = $data->{net}{$type} || 0;
    $tgt_ok{$id} = $full ? 0 : 1;
    $src_ok{$id} = ($data->{trade_id}
                    && !(($cat eq 'food' || $cat eq 'ore')
                         && $plan->{no_source}{$id}{$cat})) ? 1 : 0;
  }
  my $level = $self->equalization_level(\%net, \%src_ok, \%tgt_ok, $ids);
  my @sources = sort { $net{$b} <=> $net{$a} || $a <=> $b }
                grep { $src_ok{$_} && $net{$_} > $level } @$ids;
  my @targets = sort { $net{$a} <=> $net{$b} || $a <=> $b }
                grep { $tgt_ok{$_} && $net{$_} < $level } @$ids;
  return unless @sources && @targets;

  # A source's allowance: its equalization quota, its raw per-type
  # entry, and (food/ore) the category headroom remaining after
  # every earlier type of the category shipped.
  my %allow;
  for my $s (@sources) {
    my $a = $net{$s} - $level;
    my $entry = $self->{body}{$s}{raw_net}{$type} || 0;
    $a = $entry if $a > $entry;
    if ($cat eq 'food' || $cat eq 'ore') {
      my $budget = $plan->{budget}{$s}{$cat} || 0;
      $a = $budget if $a > $budget;
    }
    $allow{$s} = $a > 0 ? $a : 0;
  }
  my $total_allow = sum(values %allow) || 0;
  return unless $total_allow > 0;

  # Proportional fill: when the allowances cannot cover the whole
  # shortfall, every shortfall is scaled by the same fraction.
  my $total_demand = sum(map { $level - $net{$_} } @targets) || 0;
  my $scale = ($total_allow < $total_demand)
            ? $total_allow / $total_demand : 1;

  my $si = 0;
  my %attempted;
  for my $tgt (@targets) {
    my $need = ($level - $net{$tgt}) * $scale;
    next unless $need > 0;
    for (my $i = $si; $need > 0 && $i < @sources; $i++) {
      my $src = $sources[$i];
      next if $attempted{"$src|$tgt"}++;
      my $rem = $allow{$src};
      next unless $rem > 0;
      my $inc = $rem < $need ? $rem : $need;
      my $current = $self->pair_current($src, $tgt, $type);
      my $rate = 100 * int(($current + $inc) / 100);
      next if $rate < 100 || $rate == $current;
      my $delta = $rate - $current;
      if ($delta < 0) {
        # Quantization landed below a legacy chain's odd rate: a
        # shrink, kept only when the target stays non-negative
        # without the difference (the target floor).
        next unless $self->removal_is_safe($tgt, $type, -$delta, 0);
      }
      $desired->{"$src|$tgt|$type"} = {
        source => $src, target => $tgt, resource => $type, rate => $rate,
      };
      $allow{$src} -= $delta;
      $need -= $delta;
      $plan->{adj_out}{$src}{$type} += $delta;
      $plan->{adj_in}{$tgt}{$type} += $delta;
      if (($cat eq 'food' || $cat eq 'ore') && $delta > 0) {
        $plan->{budget}{$src}{$cat} -= $delta;
      }
      $self->{out}->emit_debug(sprintf(
        "desired %s: %s -> %s at %d/h (level %.0f, inc %.0f)",
        $type, $self->{body}{$src}{name}, $self->{body}{$tgt}{name},
        $rate, $level, $inc));
    }
    $si++ while $si < @sources && $allow{$sources[$si]} <= 0;
  }
  return;
}

# Would removing `amount`/h of `type` inflow leave a body
# non-negative, on raw (full-rate) flows?  Water/energy/waste: the
# summary net must stay >= 0.  Food/ore: the category summary stays
# >= 0 and the positive post-removal pool still covers the body's
# derived consumption (with the tick's proportional draw, a single
# type goes negative only when the whole pool fails to cover C).
# `$adj_type`/`$adj_cat` first shift the type's entry / the
# category's summary by planned changes; `$ctx` (type => amount)
# drains both by removals already applied this pass, so two
# same-pass victims can never jointly strand one target.
# A body with no scan data is protected: unverifiable means
# unvictimizable.
sub removal_is_safe {
  my ($self, $body_id, $type, $amount, $adj_type, $adj_cat, $ctx) = @_;
  return 1 unless ($amount || 0) > 0;
  $adj_type ||= 0;
  $adj_cat = $adj_type unless defined $adj_cat;
  $ctx ||= {};
  my $data = $self->{body}{$body_id} or return 0;
  my $status = $data->{status} or return 0;
  my $cat = $self->{type_category}{$type};
  unless (defined $cat) {
    $cat = ($type =~ /^(?:water|energy|waste)\z/) ? $type
         : ($FOOD_TYPES{$type} ? 'food' : 'ore');
  }
  return 0 unless defined $cat;
  if ($cat =~ /^(?:water|energy|waste)\z/) {
    my $net = ($status->{"${cat}_hour"} || 0) + $adj_cat - ($ctx->{$type} || 0);
    return $net - $amount >= 0 ? 1 : 0;
  }
  my %types;
  for my $u (keys %{ $data->{raw_net} }, keys %$ctx) {
    $types{$u} = 1 if ($self->{type_category}{$u} || '') eq $cat;
  }
  my ($cat_removed, $pool) = (0, 0);
  for my $u (keys %types) {
    $cat_removed += $ctx->{$u} || 0;
    my $entry = ($data->{raw_net}{$u} || 0);
    $entry += $adj_type if $u eq $type;
    $entry -= $ctx->{$u} || 0;
    $entry -= $amount if $u eq $type;
    $pool += $entry if $entry > 0;
  }
  my $summary = ($status->{"${cat}_hour"} || 0) + $adj_cat - $cat_removed;
  return 0 if $summary - $amount < 0;
  my $cons = $data->{consumption}{$cat} || 0;
  return $pool >= $cons ? 1 : 0;
}

# A victim candidate's flow may be taken only when its target keeps a
# non-negative net without it (removal_is_safe on the scan model,
# raw rates, minus every removal already applied this pass).
# Stalled chains are always safe - the server already excludes them
# from the target's flows.  Unscanned targets are protected: no
# data means no verifiable safety.
sub victim_is_safe {
  my ($self, $chain) = @_;
  return 1 if $chain->{stalled};
  my $target = $chain->{body}{id};
  my $type = $chain->{resource_type} || '';
  my $amount = $chain->{resource_hour} || 0;
  return $self->removal_is_safe($target, $type, $amount, 0, 0,
                                $self->{removals}{$target} || {});
}

# The body's post-plan raw entry for a type: the scan-time raw_net
# adjusted by every planned pair touching the body (outflow debits,
# inflow credits).
sub plan_entry {
  my ($self, $body_id, $type) = @_;
  my $raw = $self->{body}{$body_id}{raw_net}{$type} || 0;
  my $plan = $self->{plan};
  return $raw - ($plan->{adj_out}{$body_id}{$type} || 0)
            + ($plan->{adj_in}{$body_id}{$type} || 0);
}

# Euclidean distance between two bodies' star-map coordinates (both
# are already in the cached body statuses; no RPC).
sub body_distance {
  my ($self, $a, $b) = @_;
  my $sa = $self->{body}{$a}{status};
  my $sb = $self->{body}{$b}{status};
  return undef unless $sa && $sb
    && defined $sa->{x} && defined $sa->{y}
    && defined $sb->{x} && defined $sb->{y};
  return sqrt(($sa->{x} - $sb->{x}) ** 2 + ($sa->{y} - $sb->{y}) ** 2);
}

# The duty-capacity premium a daisy step adds over the direct chain:
# d(S,M) + d(M,T) - d(S,T) - zero when the intermediate sits on the
# line between source and target, never negative (a metric's triangle
# inequality - the server pools duty capacity as 2 x distance x rate
# per chain, and the constant factor cancels).  The server also
# scales distance by 100 and folds the map's wrap-around in; both
# are constant for colonies far from the map seams, so plain
# euclidean is the comparison metric.  Undef when any participant's
# coordinates are unknown.
sub re_route_cost {
  my ($self, $src, $via, $tgt) = @_;
  my $d_via = $self->body_distance($src, $via);
  my $d_out = $self->body_distance($via, $tgt);
  my $d_dir = $self->body_distance($src, $tgt);
  return undef unless defined $d_via && defined $d_out && defined $d_dir;
  return $d_via + $d_out - $d_dir;
}

# Slot fitting: sources whose desired chains exceed their Trade
# Ministry's slot limit re-route the excess through intermediaries -
# daisy chains - before anything else gives way.  A step moves one
# target's direct pair S->T to a forwarding pair M->T, where M is a
# target of the same type already receiving from S, holds a Trade
# Ministry, and has a free slot: the S->M leg grows by the moved
# rate, S spends one less chain, M spends one forwarding.  Straight
# lines always beat two legs in total duty capacity, so the premium
# each step adds is minimized globally - the cheapest feasible step
# anywhere applies first.  Forwarding never worsens the
# intermediate: its per-type entry only grows (the inflow pays for
# the extra outflow), so the sole guard is that the entry stays
# non-negative; a legacy chain on the forwarding pair fatter than
# the moved rate is a shrink for the target and needs the target
# floor.  One intermediate hop only.  A re-routed pair carrying an
# existing chain becomes a rate-0 desired entry - a delete action.
# A source still over its limit after re-routing keeps its
# largest-rate pairs and drops the rest with a visible warning.
sub fit_slots {
  my ($self, $desired) = @_;
  my $plan = $self->{plan};
  my (%count, %max);
  for my $pair (values %$desired) {
    next unless $pair->{rate} > 0;
    $count{$pair->{source}}++;
  }
  for my $id (@{ $plan->{ids} }) {
    $max{$id} = $self->{views}{$id}{max_supply_chains} || 15;
  }

  while (1) {
    my @overs = sort grep { ($count{$_} || 0) > ($max{$_} || 15) } keys %count;
    last unless @overs;
    my @cands;
    for my $src (@overs) {
      my %by_type;
      for my $pair (values %$desired) {
        next unless $pair->{source} == $src && $pair->{rate} > 0;
        push @{ $by_type{$pair->{resource}} }, $pair;
      }
      for my $type (sort keys %by_type) {
        my @pairs = @{ $by_type{$type} };
        next unless @pairs >= 2;
        for my $m_pair (@pairs) {
          my $m = $m_pair->{target};
          next unless $self->{body}{$m}{trade_id};
          next unless ($count{$m} || 0) < ($max{$m} || 15);
          for my $t_pair (@pairs) {
            my $t = $t_pair->{target};
            next if $t == $m;
            my $r = $t_pair->{rate};
            my $premium = $self->re_route_cost($src, $m, $t);
            next unless defined $premium;
            my $key_mt = "$m|$t|$type";
            # A legacy chain on the forwarding pair counts against
            # the intermediate's entry only until adopted; the entry
            # never drops below its pre-step value either way.
            my $before_mt = exists $desired->{$key_mt} ? $desired->{$key_mt}{rate} : undef;
            my $c_mt = $self->pair_current($m, $t, $type);
            my $entry_m = $self->plan_entry($m, $type)
                         + (defined $before_mt ? 0 : $c_mt);
            if ($entry_m < 0) {
              $self->{out}->emit_debug(sprintf(
                "re-route %s via %s rejected: entry %d",
                $type, $self->{body}{$m}{name} || $m, $entry_m));
              next;
            }
            if (!defined $before_mt && $c_mt > $r) {
              # The legacy M->T chain is fatter than the forwarding
              # rate: a shrink for T, excluding the moved pair's own
              # planned inflow.
              my $adj_t = ($plan->{adj_in}{$t}{$type} || 0)
                        - ($r - $self->pair_current($src, $t, $type));
              next unless $self->removal_is_safe($t, $type, $c_mt - $r, $adj_t);
            }
            push @cands, {
              cost => $r * $premium, src => $src, type => $type,
              m => $m, t => $t, rate => $r,
            };
          }
        }
      }
    }
    last unless @cands;
    my ($best) = sort {
      $a->{cost} <=> $b->{cost}
        || $a->{src} <=> $b->{src}
        || $a->{type} cmp $b->{type}
        || $a->{m} <=> $b->{m}
        || $a->{t} <=> $b->{t}
    } @cands;
    my ($src, $m, $t, $type, $r) = @{$best}{qw(src m t type rate)};
    my $key_sm = "$src|$m|$type";
    my $key_st = "$src|$t|$type";
    my $key_mt = "$m|$t|$type";
    my $before_mt = exists $desired->{$key_mt} ? $desired->{$key_mt}{rate} : undef;
    my $c_st = $self->pair_current($src, $t, $type);
    my $c_mt = $self->pair_current($m, $t, $type);
    # Rates: the S->M leg grows, the direct pair dies (a rate-0
    # entry when an existing chain must be deleted), and the
    # forwarding pair takes over.
    $desired->{$key_sm}{rate} += $r;
    if ($c_st > 0) {
      $desired->{$key_st} = { source => $src, target => $t, resource => $type, rate => 0 };
    } else {
      delete $desired->{$key_st};
    }
    if (defined $before_mt) {
      $desired->{$key_mt}{rate} += $r;
    } else {
      $desired->{$key_mt} = { source => $m, target => $t, resource => $type, rate => $r };
    }
    # Flows: S's total outflow is unchanged (moved, not added); M's
    # entry only grows; T's inflow is unchanged except for whatever
    # the adopted legacy chain carried.
    $plan->{adj_out}{$src}{$type} += $r;
    $plan->{adj_in}{$m}{$type} += $r;
    $plan->{adj_out}{$src}{$type} -= $r;
    $plan->{adj_in}{$t}{$type} -= $r;
    my $mt_delta = defined $before_mt ? $r : ($r - $c_mt);
    $plan->{adj_out}{$m}{$type} += $mt_delta;
    $plan->{adj_in}{$t}{$type} += $mt_delta;
    $count{$src}--;
    $count{$m}++;
    $self->{out}->emit_debug(sprintf(
      "re-routed %s: %s -> %s via %s at %d/h (premium %.0f)",
      $type, $self->{body}{$src}{name}, $self->{body}{$t}{name},
      $self->{body}{$m}{name}, $r, $best->{cost}));
  }

  # Last resort: a source still over its limit keeps its largest-rate
  # pairs; the dropped plan entries vanish (existing chains on them
  # are left alone) and the shortfall waits for a run with room.
  my @overs = sort grep { ($count{$_} || 0) > ($max{$_} || 15) } keys %count;
  for my $src (@overs) {
    my $max = $max{$src} || 15;
    my @mine = sort {
      $b->{rate} <=> $a->{rate}
        || join('|', $a->{target}, $a->{resource})
           cmp join('|', $b->{target}, $b->{resource})
    } grep { $_->{source} == $src && $_->{rate} > 0 } values %$desired;
    my $keep = min($max, scalar @mine);
    for my $pair (@mine[$keep .. $#mine]) {
      delete $desired->{"$pair->{source}|$pair->{target}|$pair->{resource}"};
      $self->{out}->emit(sprintf(
        "slot pressure on %s: dropping planned %s -> %s at %d/h this run",
        $self->{body}{$src}{name}, $pair->{resource},
        $self->{body}{$pair->{target}}{name} || $pair->{target}, $pair->{rate}));
    }
  }
  return;
}

sub mutation_pass {
  my ($self, $desired) = @_;
  my $limit = $self->{update};
  return unless $limit && $limit > 0;
  my @candidates;
  for my $key (sort keys %{ $desired || {} }) {
    my $d = $desired->{$key};
    my $view = $self->{views}{ $d->{source} } or next;
    my ($chain) = $self->find_chain_in_view($view, $d->{target}, $d->{resource});
    my $current = ($chain && $chain->{resource_hour}) || 0;
    if (($d->{rate} || 0) == 0) {
      # A re-routed-away pair: the chain itself must go.  Deletes
      # free a slot, so they are never crowded out of a source's
      # keep-list.
      next unless $current;
      push @candidates, { %$d, current => $current, distance => $current,
                          chain => $chain, delete => 1 };
      next;
    }
    my $distance = abs($d->{rate} - $current);
    next unless $distance;
    push @candidates, { %$d, current => $current, distance => $distance, chain => $chain };
  }
  my %by_source;
  push @{ $by_source{ $_->{source} } }, $_ for @candidates;
  my @desired_list;
  for my $source (sort keys %by_source) {
    my $view = $self->{views}{$source} || { supply_chains => [], max_supply_chains => 15 };
    my $max = $view->{max_supply_chains} || 15;
    my @sorted = sort {
      $b->{rate} <=> $a->{rate}
        || join('|', $a->{target}, $a->{resource}) cmp join('|', $b->{target}, $b->{resource})
    } @{ $by_source{$source} };
    my @deletes = grep { ($_->{rate} || 0) == 0 } @sorted;
    my @conforms = grep { ($_->{rate} || 0) > 0 } @sorted;
    my $keep = min($max, scalar @conforms);
    push @desired_list, @deletes;
    push @desired_list, @conforms[0 .. $keep - 1] if $keep > 0;
  }
  my @actions = sort {
    $b->{distance} <=> $a->{distance}
      || $b->{rate} <=> $a->{rate}
      || join('|', $a->{source}, $a->{target}, $a->{resource})
         cmp join('|', $b->{source}, $b->{target}, $b->{resource})
  } @desired_list;
  splice(@actions, $limit) if @actions > $limit;
  # Every chain the plan wants - conforming, truncated, or deleted -
  # is off the victim list: only chains the plan never mentions may
  # be replaced.
  my %desired_keys = map { $_ => 1 } keys %{ $desired || {} };
  # Removals already applied this pass, per target and type, so two
  # same-pass victims can never jointly strand one target.
  $self->{removals} = {};
  for my $action (@actions) {
    $self->apply_action(\%desired_keys, $action);
  }
  return;
}

sub apply_action {
  my ($self, $desired_keys, $action) = @_;
  my $source = $action->{source};
  my $view = $self->{views}{$source} or return;
  if (($action->{rate} || 0) == 0) {
    # A planned delete (a re-routed pair): the direct chain goes, the
    # forwarding pair carries the flow from now on.
    my ($chain) = $self->find_chain_in_view($view, $action->{target}, $action->{resource});
    return $self->apply_delete($source, $chain) if $chain;
    return;
  }
  my $max = $view->{max_supply_chains} || 15;
  if (my ($chain) = $self->find_chain_in_view($view, $action->{target}, $action->{resource})) {
    return $self->apply_update($source, $chain, $action);
  }
  my $count = scalar @{ $view->{supply_chains} || [] };
  return $self->apply_create($source, $action) if $count < $max;
  my @pool = grep {
    my $key = "$source|$_->{body}{id}|$_->{resource_type}";
    !$desired_keys->{$key};
  } @{ $view->{supply_chains} || [] };
  @pool = sort {
    my $a_match = ($a->{resource_type} || '') eq $action->{resource};
    my $b_match = ($b->{resource_type} || '') eq $action->{resource};
    $b_match <=> $a_match
      || ($b->{resource_hour} || 0) <=> ($a->{resource_hour} || 0)
      || ($a->{id} || 0) <=> ($b->{id} || 0);
  } @pool;
  # Never strand a target: each candidate victim is checked against
  # the scan model before its flow is taken away, the same-resource
  # and highest-rate preference applying only among the safe ones.
  for my $victim (@pool) {
    next unless $self->victim_is_safe($victim);
    if (($victim->{body}{id} || 0) == $action->{target}) {
      # A same-target victim always switches resource - an exact
      # match would have taken the update path above - and the old
      # inflow's removal is guarded like any other.
      return $self->apply_update($source, $victim, $action);
    }
    $self->apply_delete($source, $victim);
    return $self->apply_create($source, $action);
  }
  $self->{out}->emit(sprintf(
    "no safe victim on %s for %s -> %s: action skipped",
    $self->{body}{$source}{name}, $action->{resource},
    $self->{body}{$action->{target}}{name} || $action->{target}));
  return;
}

sub apply_update {
  my ($self, $source, $chain, $action) = @_;
  my $old_resource = $chain->{resource_type} || '';
  my $old_rate = $chain->{resource_hour} || 0;
  my $result = eval {
    $self->{client}->update_supply_chain($source, $chain->{id},
                                         $action->{resource}, $action->{rate});
  };
  if (my $e = Exception::Class->caught('LacunaRPCException')) {
    $self->{out}->emit("update chain $chain->{id} failed: " . $e->text);
    return;
  }
  die $@ if $@;
  return unless $result;
  $self->{views}{$source} = $result;
  if ($old_resource ne ($action->{resource} || '')) {
    # A resource switch takes the old inflow away from the target;
    # the guard for later victims must see it.
    $self->{removals}{ $chain->{body}{id} }{$old_resource} += $old_rate
      unless $chain->{stalled};
  }
  $self->{out}->emit(sprintf("updated chain %d to %s at %d/h on %s",
                             $chain->{id}, $action->{resource}, $action->{rate},
                             $self->{body}{$source}{name}));
  return;
}

sub apply_create {
  my ($self, $source, $action) = @_;
  my $result = eval {
    $self->{client}->create_supply_chain($source, $action->{target},
                                         $action->{resource}, $action->{rate},
                                         'balance', []);
  };
  if (my $e = Exception::Class->caught('LacunaRPCException')) {
    $self->{out}->emit("create chain $action->{resource} $source -> $action->{target}"
                       . " failed: " . $e->text);
    return;
  }
  die $@ if $@;
  return unless $result;
  $self->{views}{$source} = $result;
  $self->{out}->emit(sprintf("created chain %s from %s to %s at %d/h",
                             $action->{resource}, $self->{body}{$source}{name},
                             $self->{body}{$action->{target}}{name}, $action->{rate}));
  return;
}

sub apply_delete {
  my ($self, $source, $chain) = @_;
  my $result = eval { $self->{client}->delete_supply_chain($source, $chain->{id}) };
  if (my $e = Exception::Class->caught('LacunaRPCException')) {
    $self->{out}->emit("delete chain $chain->{id} failed: " . $e->text);
    return;
  }
  die $@ if $@;
  return unless $result;
  $self->{views}{$source} = $result;
  # The guard for later victims must see this flow go away.  A
  # stalled chain was never flowing, so its removal changes nothing.
  $self->{removals}{ $chain->{body}{id} }{ $chain->{resource_type} }
    += $chain->{resource_hour} || 0 unless $chain->{stalled};
  $self->{out}->emit(sprintf("deleted chain %d on %s",
                             $chain->{id}, $self->{body}{$source}{name}));
  return;
}

sub find_chain_in_view {
  my ($self, $view, $target_id, $resource) = @_;
  return grep {
    (($_->{body}{id} || 0) == $target_id) && (($_->{resource_type} || '') eq $resource)
  } @{ $view->{supply_chains} || [] };
}

package Cargomaster::Output;

sub new {
  my ($class, %args) = @_;
  return bless { quiet => $args{quiet} || 0, debug => $args{debug} || 0 }, $class;
}

sub emit {
  my ($self, $message) = @_;
  return if $self->{quiet};
  print Client::format_time(time()) . " cargomaster: $message\n";
  return;
}

sub emit_debug {
  my ($self, $message) = @_;
  return unless $self->{debug};
  print Client::format_time(time()) . " cargomaster: debug: $message\n";
  return;
}

package main;

sub usage {
  print <<"END";
Usage: $0 [--body Name] [options]
  --body   / -b    Colony name (repeatable; default all colonies)
  --config         Client config file (default config.json)
  --exclude-body / -x
                    Body invisible to balancing (repeatable; still reported)
  --update N       Conform up to N supply chains (default 0: report only)
  --show-chains    List active chains and fulfillment per planet
  --debug   / -d   Print debug information (repeatable for more)
  --quiet          Suppress routine output; errors still print
  --help           Show this help
END
}

sub main {
  my $config = "config.json";
  my $update = 0;
  my $show_chains = 0;
  my $debug  = 0;
  my $quiet  = 0;
  my $help   = 0;
  my (@bodies, @exclude);
  GetOptions(
    "config=s"         => \$config,
    "body|b=s"         => \@bodies,
    "exclude-body|x=s" => \@exclude,
    "update=i"         => \$update,
    "show-chains"      => \$show_chains,
    "debug+"           => \$debug,
    "quiet"            => \$quiet,
    "help"             => \$help,
  ) or die "Try '$0 --help' for usage.\n";
  usage() and exit 0 if $help;
  my $client = Client->new(config => $config);
  my $out = Cargomaster::Output->new(quiet => $quiet, debug => $debug);
  Cargomaster->new(
    client => $client,
    out    => $out,
    args   => { update => $update, show_chains => $show_chains,
                bodies => \@bodies, exclude => \@exclude },
  )->run;
  return;
}

main() unless caller;

1;
