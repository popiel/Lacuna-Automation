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
# constant (the Ore Ministry's production depends on its mining
# platforms and ships).  They are always stat-scanned: a per-type
# verdict learned from one instance must never skip another.
our %ALWAYS_SCAN_URLS = (
  "/oreministry" => 1,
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
    my ($native, $category) = $self->native_rates($data);
    $data->{native}   = $native;
    $data->{category} = $category;
    $self->{type_category}{$_} = $category->{$_} for keys %$category;
  }
  $self->apply_chains;
  return;
}

# The body summary's *_hour fields are net of chain flows (the server
# shifts production on both ends at every tick).  Chain effects are
# gathered first so natives can be derived by adding them back, and
# percent_transferred is a duty-ship capacity ratio that may exceed
# 100 - the effective shift never exceeds the chain's own rate.
sub compute_chain_flows {
  my $self = shift;
  for my $data (values %{ $self->{body} }) {
    $data->{flow} = { out => {}, in => {}, raw_out => {}, raw_in => {} };
  }
  for my $source_id (keys %{ $self->{views} }) {
    my $source = $self->{body}{$source_id} or next;
    for my $chain (@{ $self->{views}{$source_id}{supply_chains} || [] }) {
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

sub native_rates {
  my ($self, $data) = @_;
  my $status = $data->{status};
  my $flow = $data->{flow};
  my (%native, %category);
  for my $cat (qw(water energy waste)) {
    my $net = ($status && $status->{"${cat}_hour"}) || 0;
    $native{$cat} = $net + ($flow->{out}{$cat} || 0) - ($flow->{in}{$cat} || 0);
    $category{$cat} = $cat;
  }

  my $rows = ($data->{buildings} && $data->{buildings}{buildings}) || {};
  my @tyleon = grep { (($rows->{$_}{name} || '') =~ /Tyleon/) } keys %$rows;
  my $tyleon_min = @tyleon ? min(map { $rows->{$_}{level} || 0 } @tyleon) : undef;

  my (%food_share, $food_gross);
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
    my $stats_level
      = (($row->{name} || '') =~ /Tyleon/) && defined $tyleon_min ? $tyleon_min : $level;
    my $stats = $self->{client}->building_stats_for_level($url, $id, $stats_level);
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

  my $food_flow = 0;
  for my $type (keys %{ $flow->{out} }, keys %{ $flow->{in} }) {
    next unless $FOOD_TYPES{$type};
    $food_flow += ($flow->{out}{$type} || 0) - ($flow->{in}{$type} || 0);
  }
  my $food_hour = $status ? $status->{food_hour} : undef;
  if (%food_share) {
    my $total = defined $food_hour ? $food_hour + $food_flow : $food_gross;
    my $factor = $food_gross ? $total / $food_gross : 0;
    $native{$_} = $food_share{$_} * $factor for keys %food_share;
  }

  my $ore_flow = 0;
  for my $type (keys %{ $flow->{out} }, keys %{ $flow->{in} }) {
    next if $type =~ /^(?:water|energy|waste)\z/;
    next if $FOOD_TYPES{$type};
    $ore_flow += ($flow->{out}{$type} || 0) - ($flow->{in}{$type} || 0);
  }
  my $ore_hour = $status ? $status->{ore_hour} : undef;
  my $magnitude = defined $ore_hour ? $ore_hour + $ore_flow : $ore_gross;
  my $densities = ($status && $status->{ore}) || {};
  my $density_total = sum(values %$densities);
  if ($magnitude && $density_total) {
    for my $type (keys %$densities) {
      $native{$type} += $magnitude * ($densities->{$type} || 0) / $density_total;
      $category{$type} = 'ore';
    }
  }
  my $excav = $self->excavator_rates($data->{body_id});
  for my $type (keys %$excav) {
    $native{$type} += $excav->{$type};
    $category{$type} = 'ore';
  }
  return (\%native, \%category);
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

sub apply_chains {
  my $self = shift;
  for my $data (values %{ $self->{body} }) {
    my $native = $data->{native};
    my $flow = $data->{flow};
    my (%net, %raw_net, %types);
    $types{$_} = 1 for keys %$native;
    $types{$_} = 1 for keys %{ $flow->{out} }, keys %{ $flow->{in} };
    for my $type (keys %types) {
      $net{$type}
        = ($native->{$type} || 0)
          - ($flow->{out}{$type} || 0) + ($flow->{in}{$type} || 0);
      $raw_net{$type}
        = ($native->{$type} || 0)
          - ($flow->{raw_out}{$type} || 0) + ($flow->{raw_in}{$type} || 0);
      if (!defined($data->{category}{$type}) && defined $self->{type_category}{$type}) {
        $data->{category}{$type} = $self->{type_category}{$type};
      }
    }
    $data->{net}     = \%net;
    $data->{raw_net} = \%raw_net;
  }
  return;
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
        my $native = $data->{native}{$cat} || 0;
        my $net = $data->{net}{$cat} || 0;
        $self->{out}->emit($self->format_line("  $cat", $native, $net));
        next;
      }
      my @types = sort grep {
        ($data->{category}{$_} || '') eq $cat
      } keys %{ $data->{net} };
      my ($native_sum, $net_sum) = (0, 0);
      my @lines;
      for my $type (@types) {
        my $native = $data->{native}{$type} || 0;
        my $net = $data->{net}{$type} || 0;
        $native_sum += $native;
        $net_sum += $net;
        next unless $native || $net;
        push @lines, $self->format_type_line($type, $native, $net, $type_width);
      }
      $self->{out}->emit($self->format_line("  $cat", $native_sum, $net_sum));
      $self->{out}->emit($_) for @lines;
    }
  }
  return;
}

sub format_line {
  my ($self, $label, $native, $net) = @_;
  return sprintf("%-9s native %7.0f/h, after chains %7.0f/h", "$label:", $native, $net);
}

sub format_type_line {
  my ($self, $type, $native, $net, $width) = @_;
  return sprintf("    %-*s native %7.0f/h, after chains %7.0f/h",
                 $width, "$type:", $native, $net);
}

sub type_label_width {
  my ($self, $data) = @_;
  my $width = 0;
  for my $type (keys %{ $data->{net} }) {
    next unless ($data->{category}{$type} || '') =~ /^(?:ore|food)\z/;
    next unless ($data->{native}{$type} || 0) || ($data->{net}{$type} || 0);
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

sub build_desired {
  my $self = shift;
  my %desired;
  my @ids = grep { !$self->{excluded}{$_} } keys %{ $self->{body} };
  return \%desired unless @ids >= 2;
  for my $type (sort keys %{ $self->{type_category} }) {
    my $cat = $self->{type_category}{$type};
    next unless defined $cat;
    my ($source) = sort {
      (($self->{body}{$b}{net}{$type} || 0) <=> ($self->{body}{$a}{net}{$type} || 0))
        || $a <=> $b
    } grep { $self->{body}{$_}{trade_id} } @ids;
    next unless defined $source;
    my ($target) = sort {
      (($self->{body}{$a}{net}{$type} || 0) <=> ($self->{body}{$b}{net}{$type} || 0))
        || $a <=> $b
    } grep { $_ != $source } @ids;
    next unless defined $target;
    my $snet = $self->{body}{$source}{net}{$type} || 0;
    my $tnet = $self->{body}{$target}{net}{$type} || 0;
    next unless $snet > 0 && $snet > $tnet;
    my $delta = $snet - $tnet;
    my $rate = 100 * int($delta / 200);
    next unless $rate >= 100;
    my $tst = $self->{body}{$target}{status};
    if ($tst && (($tst->{"${cat}_stored"} || 0) > 0.9 * ($tst->{"${cat}_capacity"} || 0))) {
      $self->{out}->emit_debug($self->{body}{$target}{name}
                               . " above 90% ${cat} storage; skipping $type");
      next;
    }
    my $current = 0;
    my $view = $self->{views}{$source};
    if ($view) {
      my ($chain) = $self->find_chain_in_view($view, $target, $type);
      $current = ($chain && $chain->{resource_hour}) || 0;
    }
    my $guard_net = ($self->{body}{$source}{raw_net}{$type} || 0) + $current;
    my $cap = 100 * int($guard_net / 100);
    $rate = min($rate, $cap);
    next unless $rate >= 100;
    $desired{"$source|$target|$type"} = {
      source => $source, target => $target, resource => $type, rate => $rate,
    };
    $self->{out}->emit_debug(sprintf("desired %s: %s -> %s at %d/h (delta %.0f)",
      $type, $self->{body}{$source}{name}, $self->{body}{$target}{name},
      $rate, $delta));
  }
  return \%desired;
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
    my $keep = min($max, scalar @sorted);
    push @desired_list, @sorted[0 .. $keep - 1];
  }
  my @actions = sort {
    $b->{distance} <=> $a->{distance}
      || $b->{rate} <=> $a->{rate}
      || join('|', $a->{source}, $a->{target}, $a->{resource})
         cmp join('|', $b->{source}, $b->{target}, $b->{resource})
  } @desired_list;
  splice(@actions, $limit) if @actions > $limit;
  my %desired_keys
    = map { ("$_->{source}|$_->{target}|$_->{resource}" => 1) } @desired_list;
  for my $action (@actions) {
    $self->apply_action(\%desired_keys, $action);
  }
  return;
}

sub apply_action {
  my ($self, $desired_keys, $action) = @_;
  my $source = $action->{source};
  my $view = $self->{views}{$source} or return;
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
  return unless @pool;
  my $victim = $pool[0];
  if (($victim->{body}{id} || 0) == $action->{target}) {
    return $self->apply_update($source, $victim, $action);
  }
  $self->apply_delete($source, $victim);
  return $self->apply_create($source, $action);
}

sub apply_update {
  my ($self, $source, $chain, $action) = @_;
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
