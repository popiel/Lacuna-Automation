#!/usr/bin/perl
use strict;
use warnings;

use Test::More;
use File::Basename qw(dirname);
use Cwd qw(abs_path);
use File::Spec;

our $script;

BEGIN {
  $script = abs_path(File::Spec->catfile(dirname(__FILE__), '..', 'cargomaster.pl'));
  unshift @INC, dirname($script);
}
require $script;

package FakeOut;

sub new {
  my ($class, %args) = @_;
  return bless { lines => [], %args }, $class;
}

sub emit {
  my ($self, $message) = @_;
  push @{ $self->{lines} }, $message;
  return;
}

sub emit_debug {
  my ($self, $message) = @_;
  push @{ $self->{lines} }, "debug: $message";
  return;
}

sub lines { return @{ $_[0]{lines} } }

sub find {
  my ($self, $re) = @_;
  return grep { $_ =~ $re } $self->lines;
}

package FakeClient;

our $AUTOLOAD;

sub new {
  my ($class, %args) = @_;
  return bless {
    calls     => [],
    responses => $args{responses} || {},
    buildings => $args{buildings} || {},
    verdicts  => $args{verdicts}  || {},
  }, $class;
}

sub calls { return $_[0]{calls} }

sub calls_for {
  my ($self, $method) = @_;
  return grep { $_->[0] eq $method } @{ $self->{calls} };
}

sub find_building {
  my ($self, $body_id, $name) = @_;
  my $bh = $self->{buildings}{$body_id};
  return unless $bh;
  my @found = map { { %{ $bh->{$_} }, id => $_ } }
              grep { ($bh->{$_}{name} || '') eq $name } keys %$bh;
  return wantarray ? @found : ($found[-1] || undef);
}

sub building_type_verdict {
  my ($self, $url) = @_;
  push @{ $self->{calls} }, ['building_type_verdict', $url];
  return $self->{verdicts}{$url};
}

sub record_building_type_verdict {
  my ($self, $url, $building) = @_;
  push @{ $self->{calls} }, ['record_building_type_verdict', $url];
  return $self->{verdicts}{$url} = {
    food => (($building->{food_hour} || 0) > 0) ? 1 : 0,
    ore  => (($building->{ore_hour}  || 0) > 0) ? 1 : 0,
  };
}

sub AUTOLOAD {
  my $self = shift;
  my $method = $AUTOLOAD;
  $method =~ s/.*:://;
  return if $method eq 'DESTROY';
  push @{ $self->{calls} }, [$method, @_];
  my $resp = $self->{responses}{$method};
  return ref($resp) eq 'CODE' ? $resp->($self, @_) : $resp;
}

package main;

# --- world builder -----------------------------------------------------------
#
# Builds a FakeClient plus its mutable chain state.  The defaults are the
# "report world": Overlook produces food and ore, drains water/gold to
# Secret via chains; Secret has a p33 excavator stream.

sub world_client {
  my (%args) = @_;
  my $planets = $args{planets} || { 10 => 'Overlook', 20 => 'Secret' };
  my $buildings = $args{buildings} || {
    10 => {
      101 => { name => 'Algae Cropper',  level => 2, url => '/algae' },
      102 => { name => 'Wheat Farm',     level => 1, url => '/wheat' },
      103 => { name => 'Mine',           level => 3, url => '/mine' },
      104 => { name => 'Trade Ministry', level => 5, url => '/trade' },
      105 => { name => 'Space Port',     level => 5, url => '/spaceport' },
    },
    20 => {
      201 => { name => 'Trade Ministry', level => 5, url => '/trade' },
    },
  };
  my $stats = $args{stats} || {
    101 => { building => { food_hour => 200 } },
    102 => { building => { food_hour => 100 } },
    103 => { building => { ore_hour => 300 } },
    105 => { building => { food_hour => 0, ore_hour => 0 } },
  };
  my $status = $args{status} || {
    10 => { water_hour => 1200, energy_hour => 800, waste_hour => 60,
            food_hour => 300, ore_hour => 300,
            ore => { gold => 1000, bauxite => 2000 } },
    # ore_hour 987.2 = p33 stream 937.2 + the 50/h gold inflow, so the
    # derived consumption is zero and net reconciles with the summary.
    20 => { water_hour => 500, energy_hour => 400, waste_hour => -200,
            food_hour => 0, ore_hour => 987.2, ore => { gold => 500, bauxite => 500 } },
  };
  my $excavators = $args{excavators} || {};
  my $verdicts = $args{verdicts} || {};
  # max_chains: a scalar caps every body; a hashref caps only the
  # listed bodies (others default to 15).
  my $maxes = ref($args{max_chains}) eq 'HASH' ? $args{max_chains} : undef;
  my $default_max = defined($args{max_chains}) && !ref($args{max_chains})
                  ? $args{max_chains} : 15;
  my $state = {
    chains  => $args{chains} || {
      10 => [
        { id => 4242, body => { id => 20 }, resource_type => 'water',
          resource_hour => 200, percent_transferred => 100, stalled => 0 },
        { id => 4243, body => { id => 20 }, resource_type => 'gold',
          resource_hour => 100, percent_transferred => 50, stalled => 0 },
      ],
    },
    next_id => 500,
    max     => $default_max,
    maxes   => $maxes,
  };
  my $max_for = sub {
    return $state->{maxes} ? ($state->{maxes}{ $_[0] } // $state->{max}) : $state->{max};
  };
  my $client = FakeClient->new(
    buildings => $buildings,
    verdicts  => $verdicts,
    responses => {
      empire_status => { name => 'TestEmpire', id => 46, planets => $planets },
      match_planet => sub {
        my ($self, $name) = @_;
        my ($id) = grep { $planets->{$_} eq $name } sort keys %$planets;
        return $id if $id;
        LacunaRPCException->throw(code => 1002, text => "Planet name $name not found");
      },
      body_buildings => sub {
        my ($self, $body_id) = @_;
        return { buildings => $buildings->{$body_id} || {} };
      },
      estimated_body_status => sub {
        my ($self, $body_id) = @_;
        return $status->{$body_id};
      },
      building_stats_for_level => sub {
        my ($self, $url, $id, $level) = @_;
        return $stats->{$id};
      },
      view_excavators => sub {
        my ($self, $body_id) = @_;
        return $excavators->{$body_id};
      },
      supply_chains => sub {
        my ($self, $body_id) = @_;
        return { supply_chains => [ map { {%$_} } @{ $state->{chains}{$body_id} || [] } ],
                 max_supply_chains => $max_for->($body_id) };
      },
      create_supply_chain => sub {
        my ($self, $body_id, $target, $resource, $rate, $purpose, $missions) = @_;
        my $chain = { id => $state->{next_id}++, body => { id => $target },
                      resource_type => $resource, resource_hour => $rate,
                      percent_transferred => 100, stalled => 0 };
        push @{ $state->{chains}{$body_id} ||= [] }, $chain;
        return { supply_chains => [ map { {%$_} } @{ $state->{chains}{$body_id} } ],
                 max_supply_chains => $max_for->($body_id) };
      },
      update_supply_chain => sub {
        my ($self, $body_id, $chain_id, $resource, $rate) = @_;
        for my $chain (@{ $state->{chains}{$body_id} || [] }) {
          next unless $chain->{id} == $chain_id;
          $chain->{resource_type} = $resource if defined $resource;
          $chain->{resource_hour} = $rate if defined $rate;
        }
        return { supply_chains => [ map { {%$_} } @{ $state->{chains}{$body_id} || [] } ],
                 max_supply_chains => $max_for->($body_id) };
      },
      delete_supply_chain => sub {
        my ($self, $body_id, $chain_id) = @_;
        $state->{chains}{$body_id}
          = [ grep { $_->{id} != $chain_id } @{ $state->{chains}{$body_id} || [] } ];
        return { supply_chains => [ map { {%$_} } @{ $state->{chains}{$body_id} } ],
                 max_supply_chains => $max_for->($body_id) };
      },
    },
  );
  return ($client, $state);
}

sub cargomaster_under {
  my (%args) = @_;
  my ($client, $state) = world_client(%{ $args{world} || {} });
  my $out = FakeOut->new;
  my $cm = Cargomaster->new(
    client => $client,
    out    => $out,
    args   => $args{args} || {},
  );
  my $desired = $cm->run;
  return ($cm, $out, $client, $state, $desired);
}

# --- tests ------------------------------------------------------------------

subtest 'report shows per-body generation' => sub {
  plan tests => 25;
  my ($cm, $out, $client) = cargomaster_under(world => {
    excavators => {
      10 => { excavators => [ { body => { ore => { gold => 50 },
                                           subtype => 'p32' } } ] },
      20 => { excavators => [ { body => { ore => { gold => 1, bauxite => 1 },
                                           subtype => 'p33' } } ] },
    },
  });

  ok($out->find(qr/^Overlook:$/), 'Overlook block header');
  ok($out->find(qr/^Secret:$/), 'Secret block header');
  is(scalar($out->find(qr/native/)), 16, 'five categories per body plus type lines');

  # Overlook, three stages of the tick: water_hour 1200 is the net
  # (native 1400 minus the 200/h outgoing chain); ore native is gross
  # production (mine 300 split by density plus the 50/h excavator =
  # 350), chains drops the effective 50/h gold outflow, and consumption
  # is zero (ore_hour 300 = 350 gross - 50 out), so net reconciles;
  # food native is the unscaled producer sum and food_hour 300 equals
  # it, so all three food columns agree.
  ok($out->find(qr/^  water:\s+native\s+1400\/h, chains\s+1200\/h, net\s+1200\/h$/),
     'water native = summary plus the outgoing chain');
  ok($out->find(qr/^  energy:\s+native\s+800\/h, chains\s+800\/h, net\s+800\/h$/),
     'energy shown only as the category');
  ok($out->find(qr/^  waste:\s+native\s+60\/h, chains\s+60\/h, net\s+60\/h$/),
     'waste shown only as the category');
  ok($out->find(qr/^  ore:\s+native\s+350\/h, chains\s+300\/h, net\s+300\/h$/),
     'ore native = producer gross plus excavator, net = ore_hour');
  ok($out->find(qr/^    gold:\s{4}native\s+150\/h, chains\s+100\/h, net\s+100\/h$/),
     'gold: density share of gross plus excavator, minus the chain');
  ok($out->find(qr/^    bauxite:\s+native\s+200\/h, chains\s+200\/h, net\s+200\/h$/),
     'bauxite density share, untouched by chains');
  ok($out->find(qr/^  food:\s+native\s+300\/h, chains\s+300\/h, net\s+300\/h$/),
     'food aggregate matches the producers, net = food_hour');
  ok($out->find(qr/^    algae:\s{3}native\s+200\/h, chains\s+200\/h, net\s+200\/h$/),
     'algae from the Algae Cropper stats');
  ok($out->find(qr/^    wheat:\s{3}native\s+100\/h, chains\s+100\/h, net\s+100\/h$/),
     'wheat from the Wheat Farm stats');

  # Secret: water_hour 500 is the net (native 300 plus the 200/h
  # inflow); the p33 stream is native production, the 50/h gold
  # inflow shows in chains, consumption is zero (987.2 summary =
  # 937.2 gross + 50 inflow), so net reconciles.
  ok($out->find(qr/^  water:\s+native\s+300\/h, chains\s+500\/h, net\s+500\/h$/),
     'incoming water chain is already inside the target net');
  ok($out->find(qr/^  waste:\s+native\s+-200\/h, chains\s+-200\/h, net\s+-200\/h$/),
     'waste deficits print negative');
  ok($out->find(qr/^  ore:\s+native\s+937\/h, chains\s+987\/h, net\s+987\/h$/),
     'ore aggregate includes the p33 stream; net = ore_hour');
  ok($out->find(qr/^    gold:\s{4}native\s+469\/h, chains\s+519\/h, net\s+519\/h$/),
     'p33 excavator rates flatten to 468.6/h per type');
  ok($out->find(qr/^    bauxite:\s+native\s+469\/h, chains\s+469\/h, net\s+469\/h$/),
     'p33 bauxite has no chain inflow');
  ok($out->find(qr/^  food:\s+native\s+0\/h, chains\s+0\/h, net\s+0\/h$/),
     'empty food category still prints as zeros');

  # Type names are padded after the colon to the block's widest label
  # so the rate columns line up vertically.
  my @type_lines = grep { /^    \S/ } $out->lines;
  my @cols = map { index($_, 'native') } @type_lines;
  is(scalar(grep { $_ == $cols[0] } @cols), scalar @cols,
     'every type line starts its rates at the same column');

  # The non-producer Space Port was probed once for its type verdict;
  # the /trade probes found no stats, so no verdict could be recorded
  # and each Trade Ministry was scanned as well.
  is(scalar $client->calls_for('building_stats_for_level'), 6,
     'one probe per building, verdicts recorded from the responses');
  my ($spaceport) = grep { $_->[2] == 105 } $client->calls_for('building_stats_for_level');
  ok($spaceport, 'the non-producer Space Port was probed for its type');
  ok(! $out->find(qr/^    energy:/), 'no type lines under single-type categories');

  # No mutations in the default report-only run.
  is(scalar $client->calls_for('create_supply_chain'), 0, 'report-only: no creates');
  is(scalar $client->calls_for('update_supply_chain'), 0, 'report-only: no updates');
  is(scalar $client->calls_for('delete_supply_chain'), 0, 'report-only: no deletes');
};

subtest 'net column shows consumption and deficits' => sub {
  plan tests => 5;
  # Overlook grows 400/h algae and 100/h wheat and eats 250/h
  # (food_hour 250); Secret grows 100/h wheat and runs a 50/h food
  # deficit (food_hour -50).
  my ($cm, $out, $client) = cargomaster_under(world => {
    buildings => {
      10 => {
        101 => { name => 'Algae Cropper',  level => 2, url => '/algae' },
        102 => { name => 'Wheat Farm',     level => 1, url => '/wheat' },
        104 => { name => 'Trade Ministry', level => 5, url => '/trade' },
      },
      20 => {
        202 => { name => 'Wheat Farm',     level => 1, url => '/wheat' },
        201 => { name => 'Trade Ministry', level => 5, url => '/trade' },
      },
    },
    stats => {
      101 => { building => { food_hour => 400 } },
      102 => { building => { food_hour => 100 } },
      202 => { building => { food_hour => 100 } },
    },
    status => {
      10 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
              food_hour => 250, ore_hour => 0, ore => {} },
      20 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
              food_hour => -50, ore_hour => 0, ore => {} },
    },
    chains => { 10 => [], 20 => [] },
  });

  ok($out->find(qr/^    algae:\s+native\s+400\/h, chains\s+400\/h, net\s+200\/h$/),
     'native is the unscaled producer sum');
  ok($out->find(qr/^    wheat:\s+native\s+100\/h, chains\s+100\/h, net\s+50\/h$/),
     'consumption allocates proportional to production');
  ok($out->find(qr/^  food:\s+native\s+500\/h, chains\s+500\/h, net\s+250\/h$/),
     'the net total reconciles with the status food_hour');
  ok($out->find(qr/^    wheat:\s+native\s+100\/h, chains\s+100\/h, net\s+-50\/h$/),
     'a deficit body prints a negative net');
  ok($out->find(qr/^  food:\s+native\s+100\/h, chains\s+100\/h, net\s+-50\/h$/),
     'the deficit category reconciles with the status food_hour');
};

subtest 'stalled chains do not count as flow' => sub {
  plan tests => 2;
  # Overlook's gold chain to Secret is stalled - the server drops
  # stalled chains from the production table, so the report treats
  # the 100/h as not moving and Secret receives nothing.
  my ($cm, $out, $client) = cargomaster_under(world => {
    buildings => {
      10 => {
        103 => { name => 'Mine', level => 3, url => '/mine' },
        104 => { name => 'Trade Ministry', level => 5, url => '/trade' },
      },
      20 => {
        201 => { name => 'Trade Ministry', level => 5, url => '/trade' },
      },
    },
    stats => { 103 => { building => { ore_hour => 300 } } },
    status => {
      10 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
              food_hour => 0, ore_hour => 300, ore => { gold => 1000 } },
      20 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
              food_hour => 0, ore_hour => 0, ore => { gold => 1000 } },
    },
    chains => {
      10 => [
        { id => 4242, body => { id => 20, name => 'Secret' },
          resource_type => 'gold', resource_hour => 100,
          percent_transferred => 100, stalled => 1 },
      ],
    },
  });

  ok($out->find(qr/^    gold:\s+native\s+300\/h, chains\s+300\/h, net\s+300\/h$/),
     'a stalled outflow is not deducted from the source');
  my @gold_lines = grep { /^    gold:/ } $out->lines;
  is(scalar @gold_lines, 1, 'the stalled target shows no gold line');
};

subtest 'Tyleon parts always scan without level tricks' => sub {
  plan tests => 5;
  # A set at unequal levels: part A (level 5) produces 3000/h food
  # splitting across the six LCOT food types; part B (level 3)
  # produces nothing itself.  The stats call uses each instance's
  # own level - the server gates part A's output to the set's
  # minimum in its effective_level, so no client-side min-level
  # computation is needed.
  my ($cm, $out, $client) = cargomaster_under(world => {
    planets => { 10 => 'Overlook' },
    buildings => {
      10 => {
        901 => { name => 'Lost City of Tyleon (A)', level => 5, url => '/lcota' },
        902 => { name => 'Lost City of Tyleon (B)', level => 3, url => '/lcotb' },
        104 => { name => 'Trade Ministry', level => 5, url => '/trade' },
      },
    },
    stats => {
      901 => { building => { food_hour => 3000 } },
      902 => { building => { food_hour => -120 } },
    },
    status => {
      10 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
              food_hour => 3000, ore_hour => 0, ore => {} },
    },
    chains => { 10 => [] },
  });

  my ($a_call) = grep { $_->[2] == 901 } $client->calls_for('building_stats_for_level');
  ok($a_call && $a_call->[3] == 5,
     'part A is scanned at its own level, no min-level trick');
  ok((grep { $_->[2] == 902 } $client->calls_for('building_stats_for_level')),
     'part B is scanned though it produces nothing');
  ok($out->find(qr/^    burger:\s+native\s+500\/h, chains\s+500\/h, net\s+500\/h$/),
     'part A food splits across the six LCOT types');
  ok($out->find(qr/^  food:\s+native\s+3000\/h, chains\s+3000\/h, net\s+3000\/h$/),
     'the LCOT food reconciles with the status food_hour');

  # An incomplete set probes as a non-producer (effective level 0,
  # consumption still due), which would poison the verdict cache;
  # the always-scan entry keeps every part probeable regardless.
  my ($cm2, $out2, $client2) = cargomaster_under(world => {
    planets => { 10 => 'Overlook' },
    verdicts => { '/lcota' => { food => 0, ore => 0 } },
    buildings => {
      10 => {
        901 => { name => 'Lost City of Tyleon (A)', level => 5, url => '/lcota' },
        104 => { name => 'Trade Ministry', level => 5, url => '/trade' },
      },
    },
    stats => {
      901 => { building => { food_hour => -120, ore_hour => -120 } },
    },
    status => {
      10 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
              food_hour => 0, ore_hour => 0, ore => {} },
    },
    chains => { 10 => [] },
  });
  is(scalar(grep { $_->[2] == 901 } $client2->calls_for('building_stats_for_level')), 1,
     'an incomplete LCOT with a poisoned verdict is still scanned');
};

subtest 'type verdicts gate the stat scan' => sub {
  plan tests => 10;
  # Body 10: two Algae Croppers (producer type - every instance is
  # scanned for its own per-level rate), two Space Ports (non-producer
  # type - a single probe classifies the type and the other instance
  # is skipped), one Trade Ministry whose stats are unavailable (no
  # verdict can be recorded).  Body 20 reuses the Space Port verdict
  # for free but must still probe its own /trade.
  my ($cm, $out, $client) = cargomaster_under(world => {
    buildings => {
      10 => {
        101 => { name => 'Algae Cropper',  level => 2, url => '/algae' },
        102 => { name => 'Algae Cropper',  level => 7, url => '/algae' },
        104 => { name => 'Trade Ministry', level => 5, url => '/trade' },
        105 => { name => 'Space Port',     level => 5, url => '/spaceport' },
        106 => { name => 'Space Port',     level => 9, url => '/spaceport' },
      },
      20 => {
        201 => { name => 'Trade Ministry', level => 5, url => '/trade' },
        202 => { name => 'Space Port',     level => 3, url => '/spaceport' },
      },
    },
    stats => {
      101 => { building => { food_hour => 200 } },
      102 => { building => { food_hour => 700 } },
      105 => { building => { food_hour => 0, ore_hour => 0 } },
      106 => { building => { food_hour => 0, ore_hour => 0 } },
      202 => { building => { food_hour => 0, ore_hour => 0 } },
    },
    chains => { 10 => [], 20 => [] },
  });
  my @stats_calls = $client->calls_for('building_stats_for_level');
  is(scalar @stats_calls, 5, 'algae x2, spaceport x1, trade x2');
  is(scalar(grep { ($_->[1] || '') eq '/algae' } @stats_calls), 2,
     'producer type: every instance scanned for its own rate');
  is(scalar(grep { ($_->[1] || '') eq '/spaceport' } @stats_calls), 1,
     'non-producer type: one probe classifies the whole type');
  my ($probe) = grep { ($_->[1] || '') eq '/spaceport' } @stats_calls;
  ok($probe && ($probe->[2] == 105 || $probe->[2] == 106),
     'whichever instance sorts first records the verdict');
  is(scalar(grep { ($_->[1] || '') eq '/trade' } @stats_calls), 2,
     'unusable stats leave no verdict, so each /trade is probed');
  is_deeply($client->{verdicts}{'/spaceport'}, { food => 0, ore => 0 },
            'the probe recorded a non-producer verdict');
  is_deeply($client->{verdicts}{'/algae'}, { food => 1, ore => 0 },
            'the producer verdict is recorded too');

  # A pre-seeded verdict skips the probe entirely.
  my ($cm2, $out2, $client2) = cargomaster_under(world => {
    verdicts => { '/spaceport' => { food => 0, ore => 0 } },
    buildings => {
      10 => {
        101 => { name => 'Algae Cropper',  level => 2, url => '/algae' },
        105 => { name => 'Space Port',     level => 5, url => '/spaceport' },
      },
      20 => {
        201 => { name => 'Trade Ministry', level => 5, url => '/trade' },
      },
    },
    stats => { 101 => { building => { food_hour => 200 } } },
    chains => { 10 => [], 20 => [] },
  });
  my @calls2 = $client2->calls_for('building_stats_for_level');
  is(scalar(grep { ($_->[1] || '') eq '/spaceport' } @calls2), 0,
     'cached non-producer verdict skips the probe');
  ok((grep { $_->[2] == 101 } @calls2), 'unknown producer type still probed');

  # The always-scan exception: Ore Ministry output is instance-dynamic
  # (platform-driven), so a cached non-producer verdict never skips it.
  my ($cm3, $out3, $client3) = cargomaster_under(world => {
    verdicts => { '/oreministry' => { food => 0, ore => 0 } },
    buildings => {
      10 => {
        104 => { name => 'Trade Ministry', level => 5, url => '/trade' },
        107 => { name => 'Ore Ministry',   level => 3, url => '/oreministry' },
        108 => { name => 'Ore Ministry',   level => 4, url => '/oreministry' },
      },
      20 => {
        201 => { name => 'Trade Ministry', level => 5, url => '/trade' },
      },
    },
    stats => {
      107 => { building => { ore_hour => 150 } },
      108 => { building => { ore_hour => 200 } },
    },
    status => {
      10 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
              food_hour => 0, ore_hour => 350, ore => { gold => 1000 } },
      20 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
              food_hour => 0, ore_hour => 0, ore => { gold => 1000 } },
    },
    chains => { 10 => [], 20 => [] },
  });
  my @calls3 = $client3->calls_for('building_stats_for_level');
  is(scalar(grep { ($_->[1] || '') eq '/oreministry' } @calls3), 2,
     'always-scan types ignore a cached non-producer verdict');
};

subtest 'show-chains lists chains and fulfillment' => sub {
  plan tests => 18;
  # Overlook feeds Friendly (food types, then ore types) and Secret
  # (water); Friendly's energy chain back to Overlook is overstaffed
  # (3978% capacity); Third's water chain is understaffed (50%).
  my ($cm, $out, $client) = cargomaster_under(
    world => {
      planets => { 10 => 'Overlook', 20 => 'Secret', 30 => 'Friendly',
                   40 => 'Barren', 50 => 'Third' },
      buildings => {
        10 => { 104 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
        20 => { 201 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
        30 => { 301 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
        40 => { 401 => { name => 'Mine', level => 3, url => '/mine' } },
        50 => { 501 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
      },
      status => {
        10 => { water_hour => 1200, energy_hour => 800, waste_hour => 60,
                food_hour => 300, ore_hour => 300,
                ore => { gold => 1000, bauxite => 2000 } },
        20 => { water_hour => 500, energy_hour => 400, waste_hour => -200,
                food_hour => 0, ore_hour => 50, ore => { gold => 500, bauxite => 500 } },
        30 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => {} },
        40 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => {} },
        50 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => {} },
      },
      chains => {
        10 => [
          { id => 4242, body => { id => 30, name => 'Friendly' },
            resource_type => 'algae', resource_hour => 300,
            percent_transferred => 100, stalled => 0 },
          { id => 4243, body => { id => 30, name => 'Friendly' },
            resource_type => 'gold', resource_hour => 100,
            percent_transferred => 100, stalled => 1 },
          { id => 4244, body => { id => 30, name => 'Friendly' },
            resource_type => 'wheat', resource_hour => 120,
            percent_transferred => 100, stalled => 0 },
          { id => 4245, body => { id => 30, name => 'Friendly' },
            resource_type => 'bauxite', resource_hour => 50,
            percent_transferred => 100, stalled => 0 },
          { id => 4241, body => { id => 20, name => 'Secret' },
            resource_type => 'water', resource_hour => 200,
            percent_transferred => 100, stalled => 0 },
        ],
        30 => [
          { id => 5150, body => { id => 10, name => 'Overlook' },
            resource_type => 'energy', resource_hour => 80,
            percent_transferred => 3978, stalled => 0 },
        ],
        50 => [
          { id => 6160, body => { id => 10, name => 'Overlook' },
            resource_type => 'water', resource_hour => 60,
            percent_transferred => 50, stalled => 0 },
        ],
      },
    },
    args => { show_chains => 1 },
  );

  ok($out->find(qr/^Barren: no chains \(no Trade Ministry\)$/),
     'body without a ministry reports it');
  ok($out->find(qr/^Friendly: fulfillment 100% \(capacity 3978%\) \(1 of 15 slots\)$/),
     'overstaffed body caps at 100% with the raw capacity noted');
  ok($out->find(qr/^  energy -> Overlook at 80\/h$/),
     'single-chain body block');
  ok($out->find(qr/^Overlook: fulfillment 100% \(5 of 15 slots\)$/),
     'header carries slot usage');
  ok($out->find(qr/^  algae {3}-> Friendly at 300\/h$/), 'algae row');
  ok($out->find(qr/^  wheat {3}-> Friendly at 120\/h$/), 'wheat row');
  ok($out->find(qr/^  bauxite -> Friendly at {2}50\/h$/),
     'bauxite row right-aligns the short rate');
  ok($out->find(qr/^  gold {4}-> Friendly at 100\/h, stalled$/),
     'stalled chain marked');
  ok($out->find(qr/^  water {3}-> Secret {3}at 200\/h$/),
     'shorter target name padded to the column');
  ok($out->find(qr/^Secret: no chains$/), 'ministry with no chains');
  ok($out->find(qr/^Third: fulfillment 50% \(1 of 15 slots\)$/),
     'understaffed fulfillment shown as-is');
  ok($out->find(qr/^  water -> Overlook at 60\/h$/), 'Third row');

  my @o_rows = grep { /^  \S+\s+-> (?:Friendly|Secret)\s+at / } $out->lines;
  is(scalar @o_rows, 5, 'five chain rows in the Overlook block');
  my @res = map { /^  (\S+)/ ? $1 : () } @o_rows;
  is_deeply(\@res, [qw(algae wheat bauxite gold water)],
     'grouped by target, food types before ore, then the next target');
  my @arrows = map { index($_, '->') } @o_rows;
  is(scalar(grep { $_ == $arrows[0] } @arrows), 5, 'targets align in one column');
  my @ats = map { index($_, ' at ') } @o_rows;
  is(scalar(grep { $_ == $ats[0] } @ats), 5, 'rates align in one column');

  my ($cm2, $out2) = cargomaster_under();
  ok(!$out2->find(qr/fulfillment/), 'no fulfillment lines without the flag');
  ok(!$out2->find(qr/^  \S+\s+-> /), 'no chain rows without the flag');
};

subtest 'percent above 100 caps at the chain rate' => sub {
  plan tests => 2;
  # Confidence's real data: a 250/h water chain whose duty ships are so
  # overstaffed that percent_transferred reads 3978.  The chain moves
  # 250/h, never 3978% of it, and *_hour is net of that flow.
  my ($cm, $out, $client) = cargomaster_under(world => {
    planets => { 10 => 'Overlook', 20 => 'Secret' },
    buildings => {
      10 => { 104 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
      20 => { 201 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
    },
    stats => {},
    status => {
      10 => { water_hour => 1130, energy_hour => 0, waste_hour => 0,
              food_hour => 0, ore_hour => 0, ore => {} },
      20 => { water_hour => 700, energy_hour => 0, waste_hour => 0,
              food_hour => 0, ore_hour => 0, ore => {} },
    },
    chains => {
      10 => [
        { id => 2392, body => { id => 20 }, resource_type => 'water',
          resource_hour => 250, percent_transferred => 3978, stalled => 0 },
      ],
    },
  });
  ok($out->find(qr/^  water:\s+native\s+1380\/h, chains\s+1130\/h, net\s+1130\/h$/),
     'source: native = net *_hour plus the capped outflow');
  ok($out->find(qr/^  water:\s+native\s+450\/h, chains\s+700\/h, net\s+700\/h$/),
     'target: net *_hour already includes the capped inflow');
};

subtest 'desired set quantizes, guards, and skips' => sub {
  plan tests => 8;
  my ($cm, $out, $client, $state, $desired) = cargomaster_under(
    world => {
      planets => { 10 => 'Overlook', 20 => 'Secret', 30 => 'Noseeum' },
      buildings => {
        10 => {
          101 => { name => 'Algae Cropper',  level => 1, url => '/algae' },
          103 => { name => 'Mine',          level => 3, url => '/mine' },
          104 => { name => 'Trade Ministry', level => 5, url => '/trade' },
        },
        20 => {
          201 => { name => 'Trade Ministry', level => 5, url => '/trade' },
        },
        30 => {
          301 => { name => 'Wheat Farm', level => 1, url => '/wheat' },
        },
      },
      stats => {
        101 => { building => { food_hour => 1000 } },
        103 => { building => { ore_hour => 300 } },
        301 => { building => { food_hour => 500 } },
      },
      status => {
        10 => { water_hour => 400, energy_hour => 90, waste_hour => 0,
                food_hour => 1000, ore_hour => 300, ore => { gold => 1000 } },
        20 => { water_hour => -600, energy_hour => 10, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => { gold => 500 },
                food_stored => 95, food_capacity => 100 },
        30 => { water_hour => 5000, energy_hour => 3000, waste_hour => 0,
                food_hour => 500, ore_hour => 0, ore => { gold => 100 } },
      },
      chains => { 10 => [] },
    },
    args => { update => 0, exclude => ['Noseeum'] },
  );

  my %expected = (
    '10|20|water' => 400,   # spread 1000 -> 500, capped by source net 400
    '10|20|gold'  => 100,   # spread 300 -> 150 floored to the 100 quanta
  );
  is_deeply([sort keys %$desired], [sort keys %expected],
            'only the guarded, quantized chains are desired');
  is($desired->{'10|20|water'}{rate}, 400, 'never-negative guard caps at source net');
  is($desired->{'10|20|gold'}{rate}, 100, 'rate floors to a multiple of 100');
  ok(!exists $desired->{'10|20|algae'}, 'target above 90% food storage is skipped');
  ok(!exists $desired->{'10|20|energy'}, 'spread below the 100/h quanta adds nothing');
  ok(!$out->find(qr/desired .*30 /), 'excluded body is never a chain endpoint');
  ok($out->find(qr/^excluding Noseeum from balancing$/),
     'exclusion is reported');
  is(scalar $client->calls_for('create_supply_chain'), 0,
     'update 0 leaves chains untouched');
};

subtest 'guard reserves consumption before chains' => sub {
  plan tests => 4;
  # Overlook mines 1000/h gold and imports 500/h from Third, but
  # digests eat 200/h (ore_hour 1300), leaving 1300/h net of the
  # consumption.  Secret is 1500/h and Third 600/h in deficit (Third
  # overships gold through legacy chains it cannot cover).  The
  # equalization level floors at zero, so the quota is the full net
  # 1300 - the consumption is reserved before anything ships - and
  # the capped supply splits proportionally over both shortfalls
  # (928.57 and 371.43), quantized per pair to 900 and 300.
  my ($cm, $out, $client, $state, $desired) = cargomaster_under(world => {
    planets => { 10 => 'Overlook', 20 => 'Secret', 30 => 'Third' },
    buildings => {
      10 => {
        103 => { name => 'Mine', level => 3, url => '/mine' },
        104 => { name => 'Trade Ministry', level => 5, url => '/trade' },
      },
      20 => { 201 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
      30 => { 301 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
    },
    stats => { 103 => { building => { ore_hour => 1000 } } },
    status => {
      10 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
              food_hour => 0, ore_hour => 1300, ore => { gold => 1000 } },
      20 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
              food_hour => 0, ore_hour => -1500, ore => { gold => 500 } },
      30 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
              food_hour => 0, ore_hour => 0, ore => {} },
    },
    chains => {
      10 => [], 20 => [],
      30 => [
        { id => 9001, body => { id => 10, name => 'Overlook' },
          resource_type => 'gold', resource_hour => 500,
          percent_transferred => 100, stalled => 0 },
        { id => 9002, body => { id => 20, name => 'Secret' },
          resource_type => 'gold', resource_hour => 100,
          percent_transferred => 100, stalled => 0 },
      ],
    },
  });

  is($desired->{'10|20|gold'}{rate}, 900,
     'proportional share of the post-consumption quota, quantized');
  is($desired->{'10|30|gold'}{rate}, 300,
     'the second deficit shares the capped supply');
  is(scalar keys %$desired, 2, 'no other chains desired');

  # With consumption eating 1450/h of the 1500/h pool (ore_hour 50),
  # the coverage allowance floors below the 100/h quanta: no chain.
  my ($cm2, $out2, $client2, $state2, $desired2) = cargomaster_under(world => {
    planets => { 10 => 'Overlook', 20 => 'Secret', 30 => 'Third' },
    buildings => {
      10 => {
        103 => { name => 'Mine', level => 3, url => '/mine' },
        104 => { name => 'Trade Ministry', level => 5, url => '/trade' },
      },
      20 => { 201 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
      30 => { 301 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
    },
    stats => { 103 => { building => { ore_hour => 1000 } } },
    status => {
      10 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
              food_hour => 0, ore_hour => 50, ore => { gold => 1000 } },
      20 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
              food_hour => 0, ore_hour => -1000, ore => { gold => 500 } },
      30 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
              food_hour => 0, ore_hour => 0, ore => {} },
    },
    chains => {
      10 => [], 20 => [],
      30 => [
        { id => 9001, body => { id => 10, name => 'Overlook' },
          resource_type => 'gold', resource_hour => 500,
          percent_transferred => 100, stalled => 0 },
        { id => 9002, body => { id => 20, name => 'Secret' },
          resource_type => 'gold', resource_hour => 100,
          percent_transferred => 100, stalled => 0 },
      ],
    },
  });

  ok(!exists $desired2->{'10|20|gold'},
     'a source that cannot cover its own consumption ships nothing');
};

subtest 'equalization spreads chains across deficits' => sub {
  plan tests => 4;
  # One surplus body and two colonies with no water production at
  # all: the level lands at one third of the surplus, so the source
  # ships one straight-line chain to each deficit body instead of
  # daisy-chaining through the first target it feeds.  Neither
  # target needs a Trade Ministry to receive.
  my ($cm, $out, $client, $state, $desired) = cargomaster_under(world => {
    planets => { 10 => 'Source', 20 => 'ColonyB', 30 => 'ColonyC' },
    buildings => {
      10 => { 104 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
      20 => {},
      30 => {},
    },
    status => {
      10 => { water_hour => 3000, energy_hour => 0, waste_hour => 0,
              food_hour => 0, ore_hour => 0, ore => {} },
      20 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
              food_hour => 0, ore_hour => 0, ore => {} },
      30 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
              food_hour => 0, ore_hour => 0, ore => {} },
    },
    chains => { 10 => [] },
  });

  is_deeply([sort keys %$desired], ['10|20|water', '10|30|water'],
            'one straight-line chain per deficit body');
  is($desired->{'10|20|water'}{rate}, 1000, 'colony B raised to the level');
  is($desired->{'10|30|water'}{rate}, 1000, 'colony C raised to the level');
  is(scalar $client->calls_for('create_supply_chain'), 0,
     'planning alone makes no RPCs');
};

subtest 'capped supply distributes proportionally' => sub {
  plan tests => 3;
  # The source can spare only its 400/h net against two equal 600/h
  # shortfalls: the level floors at zero, the quota is 400, and the
  # shortfall scale 1/3 leaves each target a 200/h chain - both
  # deficits converge together rather than one filling first.
  my ($cm, $out, $client, $state, $desired) = cargomaster_under(world => {
    planets => { 10 => 'Source', 20 => 'DryB', 30 => 'DryC' },
    buildings => {
      10 => { 104 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
    },
    status => {
      10 => { water_hour => 400, energy_hour => 0, waste_hour => 0,
              food_hour => 0, ore_hour => 0, ore => {} },
      20 => { water_hour => -600, energy_hour => 0, waste_hour => 0,
              food_hour => 0, ore_hour => 0, ore => {} },
      30 => { water_hour => -600, energy_hour => 0, waste_hour => 0,
              food_hour => 0, ore_hour => 0, ore => {} },
    },
    chains => { 10 => [] },
  });

  is($desired->{'10|20|water'}{rate}, 200, 'first deficit gets its third');
  is($desired->{'10|30|water'}{rate}, 200, 'second deficit gets its third');
  is(scalar keys %$desired, 2, 'no other chains desired');
};

subtest 'quantization shrink respects the target floor' => sub {
  plan tests => 4;
  # A legacy chain at an odd 150/h and a tiny 25/h spread: the
  # proposed rate (175) quantizes down to 100 - a 50/h shrink off
  # the legacy rate.  With the target holding a 55/h net the shrink
  # is safe (5/h remains) and the pair is planned; with only a 30/h
  # net the floor rejects it and the chain is left alone.
  my ($cm, $out, $client, $state, $desired) = cargomaster_under(world => {
    planets => { 10 => 'Overlook', 20 => 'Dependent' },
    buildings => {
      10 => { 104 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
      20 => { 201 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
    },
    status => {
      10 => { water_hour => 105, energy_hour => 0, waste_hour => 0,
              food_hour => 0, ore_hour => 0, ore => {} },
      20 => { water_hour => 55, energy_hour => 0, waste_hour => 0,
              food_hour => 0, ore_hour => 0, ore => {} },
    },
    chains => {
      10 => [
        { id => 4242, body => { id => 20 }, resource_type => 'water',
          resource_hour => 150, percent_transferred => 100, stalled => 0 },
      ],
    },
  });

  is($desired->{'10|20|water'}{rate}, 100,
     'a safe shrink conforms the odd legacy rate down');
  is(scalar keys %$desired, 1, 'only the water pair');

  my ($cm2, $out2, $client2, $state2, $desired2) = cargomaster_under(world => {
    planets => { 10 => 'Overlook', 20 => 'Dependent' },
    buildings => {
      10 => { 104 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
      20 => { 201 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
    },
    status => {
      10 => { water_hour => 105, energy_hour => 0, waste_hour => 0,
              food_hour => 0, ore_hour => 0, ore => {} },
      20 => { water_hour => 30, energy_hour => 0, waste_hour => 0,
              food_hour => 0, ore_hour => 0, ore => {} },
    },
    chains => {
      10 => [
        { id => 4242, body => { id => 20 }, resource_type => 'water',
          resource_hour => 150, percent_transferred => 100, stalled => 0 },
      ],
    },
  });

  ok(!exists $desired2->{'10|20|water'},
     'a shrink that would strand the target is not planned');
  is(scalar keys %$desired2, 0, 'the legacy chain is left alone');
};

subtest 'slot pressure re-routes through intermediates' => sub {
  plan tests => 7;
  # One water source with a single chain slot and three dry colonies
  # (two with Trade Ministries, one without).  The equalized plan
  # wants three direct chains (700/h each); the slot fitting moves
  # two of them through the nearest colony, collinear with the
  # source, so the daisy premium is zero and the source ends up
  # shipping one fat 2100/h leg that the intermediate forwards.
  my ($cm, $out, $client, $state, $desired) = cargomaster_under(
    world => {
      planets => { 10 => 'Source', 20 => 'Relay', 30 => 'ColonyC', 40 => 'FarOut' },
      buildings => {
        10 => { 104 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
        20 => { 201 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
        30 => { 301 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
        40 => {},
      },
      status => {
        10 => { water_hour => 3000, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => {}, x => 0, y => 0 },
        20 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => {}, x => 100, y => 0 },
        30 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => {}, x => 200, y => 0 },
        40 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => {}, x => 500, y => 0 },
      },
      chains => { 10 => [] },
      max_chains => { 10 => 1 },
    },
    args => { update => 30 },
  );

  is_deeply([sort keys %$desired],
            ['10|20|water', '20|30|water', '20|40|water'],
            'the over-slot source keeps one leg; the relay forwards two');
  is($desired->{'10|20|water'}{rate}, 2100, 'the source leg carries all three shares');
  is($desired->{'20|30|water'}{rate}, 700, 'forwarding pair to colony C');
  is($desired->{'20|40|water'}{rate}, 700, 'forwarding pair to the far colony');
  is(scalar $client->calls_for('create_supply_chain'), 3, 'three creates, no updates');
  is(scalar $client->calls_for('update_supply_chain'), 0, 'nothing to update in place');
  ok(!$out->find(qr/slot pressure/), 'no truncation needed');
};

subtest 'a re-routed existing chain becomes a delete action' => sub {
  plan tests => 7;
  # The source holds two legacy water chains (one to the relay, one
  # to a colony) and has a single slot.  The equalized plan grows
  # all three legs; slot fitting moves two of them through the
  # relay.  The moved pair to the colony carries an existing chain,
  # so it becomes a rate-0 desired entry - a delete action - and
  # the forwarding pair takes over the flow.
  my ($cm, $out, $client, $state, $desired) = cargomaster_under(
    world => {
      planets => { 10 => 'Source', 20 => 'Relay', 30 => 'ColonyC', 40 => 'FarOut' },
      buildings => {
        10 => { 104 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
        20 => { 201 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
        30 => { 301 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
        40 => {},
      },
      status => {
        10 => { water_hour => 2100, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => {}, x => 0, y => 0 },
        20 => { water_hour => 400, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => {}, x => 100, y => 0 },
        30 => { water_hour => 500, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => {}, x => 200, y => 0 },
        40 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => {}, x => 500, y => 0 },
      },
      chains => {
        10 => [
          { id => 4242, body => { id => 20 }, resource_type => 'water',
            resource_hour => 400, percent_transferred => 100, stalled => 0 },
          { id => 4243, body => { id => 30 }, resource_type => 'water',
            resource_hour => 500, percent_transferred => 100, stalled => 0 },
        ],
      },
      max_chains => { 10 => 1 },
    },
    args => { update => 30 },
  );

  is($desired->{'10|20|water'}{rate}, 2100, 'source leg grows to the full share');
  is($desired->{'10|30|water'}{rate}, 0, 'the moved pair becomes a delete');
  is_deeply([sort grep { $desired->{$_}{rate} > 0 } keys %$desired],
            ['10|20|water', '20|30|water', '20|40|water'],
            'live chains: one source leg plus two forwarding legs');

  is(scalar $client->calls_for('update_supply_chain'), 1, 'the legacy relay chain grows');
  my ($upd) = $client->calls_for('update_supply_chain');
  is_deeply([@$upd[1..4]], [10, 4242, 'water', 2100], 'relay leg conformed in place');
  is(scalar $client->calls_for('create_supply_chain'), 2, 'two forwarding creates');
  my ($del) = $client->calls_for('delete_supply_chain');
  is_deeply([@$del[1..2]], [10, 4243], 'the moved legacy chain is deleted');
};

subtest 'no feasible re-route truncates with a warning' => sub {
  plan tests => 4;
  # Both potential intermediates bleed water through their own
  # legacy chains faster than the plan can feed them (their entries
  # stay negative), so no re-route is feasible and the source keeps
  # only its largest-rate pair; the dropped plan entry warns.
  my ($cm, $out, $client, $state, $desired) = cargomaster_under(
    world => {
      planets => { 10 => 'Source', 20 => 'Leaky', 30 => 'Weepy', 40 => 'Dump' },
      buildings => {
        10 => { 104 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
        20 => { 201 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
        30 => { 301 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
        40 => {},
      },
      status => {
        10 => { water_hour => 2000, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => {}, x => 0, y => 0 },
        20 => { water_hour => -3000, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => {}, x => 100, y => 0 },
        30 => { water_hour => -500, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => {}, x => 200, y => 0 },
        40 => { water_hour => 3500, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => {}, x => 500, y => 0 },
      },
      chains => {
        10 => [],
        20 => [
          { id => 5101, body => { id => 40 }, resource_type => 'water',
            resource_hour => 3000, percent_transferred => 100, stalled => 0 },
        ],
        30 => [
          { id => 5102, body => { id => 40 }, resource_type => 'water',
            resource_hour => 500, percent_transferred => 100, stalled => 0 },
        ],
      },
      max_chains => 1,
    },
  );

  is_deeply([sort keys %$desired], ['10|20|water'],
            'only the largest-rate pair survives the truncation');
  is($desired->{'10|20|water'}{rate}, 1700, 'the kept pair keeps its full rate');
  ok($out->find(qr/^slot pressure on Source: dropping planned water -> Weepy at 200\/h this run$/),
     'the dropped plan entry warns visibly');
  ok(!$out->find(qr/re-routed/), 'no re-route was applied');
};

subtest 'victim replacement skips unsafe victims' => sub {
  plan tests => 7;
  # The source is at its slot cap holding two legacy chains: water
  # to a colony that lives on it (its water net would go negative
  # without the inflow) and a fat energy chain to a colony with
  # plenty.  The same-resource/highest-rate preference ranks the
  # water chain first, but the safety guard rejects it and the
  # energy chain takes the fall instead.
  my ($cm, $out, $client, $state, $desired) = cargomaster_under(
    world => {
      planets => { 10 => 'Source', 20 => 'FullDepot', 30 => 'Steady',
                   40 => 'Level' },
      buildings => {
        10 => {
          103 => { name => 'Mine',           level => 3, url => '/mine' },
          104 => { name => 'Trade Ministry', level => 5, url => '/trade' },
        },
        20 => {},
        30 => {
          301 => { name => 'Trade Ministry', level => 5, url => '/trade' },
          303 => { name => 'Mine',           level => 3, url => '/mine' },
        },
        40 => { 401 => { name => 'Mine', level => 3, url => '/mine' } },
      },
      stats => {
        103 => { building => { ore_hour => 1000 } },
        303 => { building => { ore_hour => 500 } },
        401 => { building => { ore_hour => 500 } },
      },
      status => {
        10 => { water_hour => 0, energy_hour => 200, waste_hour => 0,
                food_hour => 0, ore_hour => 1000, ore => { gold => 1000 } },
        20 => { water_hour => 50, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => {},
                water_stored => 9500, water_capacity => 10000 },
        30 => { water_hour => 0, energy_hour => 100, waste_hour => 0,
                food_hour => 0, ore_hour => 500, ore => { gold => 500 } },
        40 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 500, ore => { gold => 500 } },
      },
      chains => {
        10 => [
          { id => 4242, body => { id => 20 }, resource_type => 'water',
            resource_hour => 150, percent_transferred => 100, stalled => 0 },
          { id => 5101, body => { id => 30 }, resource_type => 'energy',
            resource_hour => 50, percent_transferred => 100, stalled => 0 },
        ],
      },
      max_chains => { 10 => 2 },
    },
    args => { update => 10 },
  );

  is_deeply([sort keys %$desired], ['10|20|gold'],
            'one desired gold pair to the lone deficit body');
  is($desired->{'10|20|gold'}{rate}, 500, 'the pair carries the full quota');
  is(scalar $client->calls_for('delete_supply_chain'), 1,
     'exactly one chain gives up its slot');
  my ($del) = $client->calls_for('delete_supply_chain');
  is_deeply([@$del[1..2]], [10, 5101],
            'the safe energy chain is the victim, not the lifeline');
  is(scalar $client->calls_for('create_supply_chain'), 1,
     'the gold pair takes the freed slot');
  my ($water) = grep { $_->{resource_type} eq 'water' } @{ $state->{chains}{10} };
  is(($water && $water->{resource_hour}), 150,
     'the lifeline water chain survives untouched');
  ok(!$out->find(qr/no safe victim/), 'a safe victim existed');
};

subtest 'a stalled victim is exempt from the guard' => sub {
  plan tests => 4;
  # A stalled chain moves nothing - the server already excludes it
  # from the target's flows - so replacing it can never strand the
  # target, even one whose water balance is deeply negative.
  my ($cm, $out, $client, $state, $desired) = cargomaster_under(
    world => {
      planets => { 10 => 'Source', 20 => 'Dependent' },
      buildings => {
        10 => {
          103 => { name => 'Mine',           level => 3, url => '/mine' },
          104 => { name => 'Trade Ministry', level => 5, url => '/trade' },
        },
        20 => { 201 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
      },
      stats => { 103 => { building => { ore_hour => 300 } } },
      status => {
        10 => { water_hour => 550, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 300, ore => { gold => 1000 } },
        20 => { water_hour => -100, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => {},
                water_stored => 9500, water_capacity => 10000 },
      },
      chains => {
        10 => [
          { id => 4242, body => { id => 20 }, resource_type => 'water',
            resource_hour => 150, percent_transferred => 100, stalled => 1 },
        ],
      },
      max_chains => 1,
    },
    args => { update => 5 },
  );

  is(scalar $client->calls_for('update_supply_chain'), 1,
     'the stalled victim is re-purposed in place');
  my ($upd) = $client->calls_for('update_supply_chain');
  is_deeply([@$upd[1..4]], [10, 4242, 'gold', 100],
            'stalled chain switches to the desired resource');
  is(scalar $client->calls_for('create_supply_chain'), 0, 'no create needed');
  is(scalar $client->calls_for('delete_supply_chain'), 0, 'no delete needed');
};

subtest 'unscanned victim targets are protected' => sub {
  plan tests => 5;
  # A --body run sees only two colonies; the source's legacy chain
  # targets a third body that was never scanned.  No scan data means
  # no verifiable safety, so the chain is not victimizable and the
  # action warns and drops instead.
  my ($cm, $out, $client, $state, $desired) = cargomaster_under(
    world => {
      planets => { 10 => 'SourceA', 20 => 'ColonyB', 30 => 'Ghost' },
      buildings => {
        10 => {
          103 => { name => 'Mine',           level => 3, url => '/mine' },
          104 => { name => 'Trade Ministry', level => 5, url => '/trade' },
        },
        20 => {},
      },
      stats => { 103 => { building => { ore_hour => 300 } } },
      status => {
        10 => { water_hour => 400, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 300, ore => { gold => 1000 } },
        20 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => {},
                water_stored => 9500, water_capacity => 10000 },
      },
      chains => {
        10 => [
          { id => 4242, body => { id => 30 }, resource_type => 'water',
            resource_hour => 150, percent_transferred => 100, stalled => 0 },
        ],
      },
      max_chains => 1,
    },
    args => { update => 5, bodies => ['SourceA', 'ColonyB'] },
  );

  is_deeply([sort keys %$desired], ['10|20|gold'],
            'the desired set plans the gold pair only');
  is(scalar $client->calls_for('create_supply_chain'), 0, 'no create happens');
  is(scalar $client->calls_for('update_supply_chain'), 0, 'no update happens');
  is(scalar $client->calls_for('delete_supply_chain'), 0, 'the unverifiable chain is never deleted');
  ok($out->find(qr/^no safe victim on SourceA for gold -> ColonyB: action skipped$/),
     'the dropped action warns visibly');
};

subtest 'same-pass removals accumulate' => sub {
  plan tests => 7;
  # Two capped sources each want a gold pair and each holds a water
  # chain feeding the same dependent colony (net 600 = -300 native
  # plus 500 and 400 inflow).  Either chain alone can be spared
  # (600 - 500 >= 0), so the first action takes the closer source's
  # chain in a same-target resource switch; the guard then sees the
  # accumulated 500/h removal and blocks the second source's action,
  # which warns and drops rather than leaving the colony at -300.
  my ($cm, $out, $client, $state, $desired) = cargomaster_under(
    world => {
      planets => { 10 => 'SourceA', 20 => 'SourceB', 30 => 'Dependent',
                   40 => 'ColonyD' },
      buildings => {
        10 => {
          103 => { name => 'Mine',           level => 3, url => '/mine' },
          104 => { name => 'Trade Ministry', level => 5, url => '/trade' },
        },
        20 => {
          203 => { name => 'Mine',           level => 3, url => '/mine' },
          204 => { name => 'Trade Ministry', level => 5, url => '/trade' },
        },
        30 => {},
        40 => {},
      },
      stats => {
        103 => { building => { ore_hour => 300 } },
        203 => { building => { ore_hour => 300 } },
      },
      status => {
        10 => { water_hour => 1000, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 300, ore => { gold => 1000 } },
        20 => { water_hour => 1000, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 300, ore => { gold => 1000 } },
        30 => { water_hour => 600, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => {},
                water_stored => 9500, water_capacity => 10000 },
        40 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => { gold => 500 },
                water_stored => 9500, water_capacity => 10000 },
      },
      chains => {
        10 => [
          { id => 4242, body => { id => 30 }, resource_type => 'water',
            resource_hour => 500, percent_transferred => 100, stalled => 0 },
        ],
        20 => [
          { id => 5101, body => { id => 30 }, resource_type => 'water',
            resource_hour => 400, percent_transferred => 100, stalled => 0 },
        ],
      },
      max_chains => { 10 => 1, 20 => 1 },
    },
    args => { update => 30 },
  );

  is_deeply([sort keys %$desired], ['10|30|gold', '20|40|gold'],
            'one gold pair per source');
  is(scalar $client->calls_for('update_supply_chain'), 1,
     'the first source switches its victim chain in place');
  my ($upd) = $client->calls_for('update_supply_chain');
  is_deeply([@$upd[1..4]], [10, 4242, 'gold', 100],
            'the first water chain becomes the gold pair');
  is(scalar $client->calls_for('create_supply_chain'), 0,
     'the second source never gets its create');
  is(scalar $client->calls_for('delete_supply_chain'), 0,
     'no delete happened anywhere');
  ok($out->find(qr/^no safe victim on SourceB for gold -> ColonyD: action skipped$/),
     'the accumulated removal blocks and warns');
  my ($water20) = grep { $_->{resource_type} eq 'water' } @{ $state->{chains}{20} };
  is(($water20 && $water20->{resource_hour}), 400,
     'the second lifeline survives');
};

subtest 'mutation pass conforms chains' => sub {
  plan tests => 9;
  # Existing water chain 10->20 at 100; water_hour 400 is net, so the
  # native is 500 and the guard (raw_net 400 + current 100) allows a
  # desired rate of 500 (distance 400); no gold chain (desired 100:
  # distance 100, a create).  --update 5 does both.
  my ($cm, $out, $client, $state) = cargomaster_under(
    world => {
      planets => { 10 => 'Overlook', 20 => 'Secret' },
      buildings => {
        10 => {
          103 => { name => 'Mine',           level => 3, url => '/mine' },
          104 => { name => 'Trade Ministry', level => 5, url => '/trade' },
        },
        20 => { 201 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
      },
      stats => { 103 => { building => { ore_hour => 300 } } },
      status => {
        10 => { water_hour => 400, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 300, ore => { gold => 1000 } },
        20 => { water_hour => -600, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => { gold => 500 } },
      },
      chains => {
        10 => [
          { id => 4242, body => { id => 20 }, resource_type => 'water',
            resource_hour => 100, percent_transferred => 100, stalled => 0 },
        ],
      },
    },
    args => { update => 5 },
  );

  is(scalar $client->calls_for('update_supply_chain'), 1, 'one update');
  my ($upd) = $client->calls_for('update_supply_chain');
  is_deeply([@$upd[1..4]], [10, 4242, 'water', 500], 'existing chain conformed to desired');
  is(scalar $client->calls_for('create_supply_chain'), 1, 'one create');
  my ($cre) = $client->calls_for('create_supply_chain');
  is_deeply([@$cre[1..6]], [10, 20, 'gold', 100, 'balance', []],
            'new chain created with balance purpose');
  is(scalar $client->calls_for('delete_supply_chain'), 0, 'no deletes needed');
  ok($out->find(qr/^updated chain 4242 to water at 500\/h on Overlook$/),
     'update reported');
  ok($out->find(qr/^created chain gold from Overlook to Secret at 100\/h$/),
     'create reported');
  is(scalar @{ $state->{chains}{10} }, 2, 'state holds both chains');
  is(($state->{chains}{10}[0]{resource_hour}), 500, 'water rate conformed in state');
};

subtest '--update N caps the action list, furthest first' => sub {
  plan tests => 4;
  my ($cm, $out, $client) = cargomaster_under(
    world => {
      planets => { 10 => 'Overlook', 20 => 'Secret' },
      buildings => {
        10 => {
          103 => { name => 'Mine',           level => 3, url => '/mine' },
          104 => { name => 'Trade Ministry', level => 5, url => '/trade' },
        },
        20 => { 201 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
      },
      stats => { 103 => { building => { ore_hour => 300 } } },
      status => {
        10 => { water_hour => 400, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 300, ore => { gold => 1000 } },
        20 => { water_hour => -600, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => { gold => 500 } },
      },
      chains => {
        10 => [
          { id => 4242, body => { id => 20 }, resource_type => 'water',
            resource_hour => 100, percent_transferred => 100, stalled => 0 },
        ],
      },
    },
    args => { update => 1 },
  );

  is(scalar $client->calls_for('update_supply_chain'), 1,
     'the single allowed mutation happened');
  my ($upd) = $client->calls_for('update_supply_chain');
  is_deeply([@$upd[1..4]], [10, 4242, 'water', 500],
            'the furthest-from-desired chain wins the one slot');
  is(scalar $client->calls_for('create_supply_chain'), 0,
     'the nearer gold create is deferred');
  is(scalar $client->calls_for('delete_supply_chain'), 0, 'no deletes');
};

subtest 'slot cap replaces a victim in place' => sub {
  plan tests => 5;
  # Source 10 is at its slot cap (max 1) holding an energy chain to
  # 20 (not desired - both bodies' energy nets sit at the common
  # level).  The desired water chain (distance 400) takes the slot
  # by updating the victim in place - same target.
  my ($cm, $out, $client, $state) = cargomaster_under(
    world => {
      planets => { 10 => 'Overlook', 20 => 'Secret' },
      buildings => {
        10 => {
          103 => { name => 'Mine',           level => 3, url => '/mine' },
          104 => { name => 'Trade Ministry', level => 5, url => '/trade' },
        },
        20 => { 201 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
      },
      stats => { 103 => { building => { ore_hour => 300 } } },
      status => {
        10 => { water_hour => 400, energy_hour => 200, waste_hour => 0,
                food_hour => 0, ore_hour => 300,
                ore => { gold => 1000, bauxite => 1000 } },
        20 => { water_hour => -600, energy_hour => 200, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => { gold => 500, bauxite => 500 } },
      },
      chains => {
        10 => [
          { id => 4242, body => { id => 20 }, resource_type => 'energy',
            resource_hour => 50, percent_transferred => 100, stalled => 0 },
        ],
      },
      max_chains => 1,
    },
    args => { update => 5 },
  );

  is(scalar $client->calls_for('update_supply_chain'), 1,
     'same-target victim is updated in place');
  my ($upd) = $client->calls_for('update_supply_chain');
  is_deeply([@$upd[1..4]], [10, 4242, 'water', 400],
            'victim slot re-purposed to the desired chain');
  is(scalar $client->calls_for('create_supply_chain'), 0,
     'no create when the victim already targets the body');
  is(scalar $client->calls_for('delete_supply_chain'), 0, 'no delete needed');
  is(scalar @{ $state->{chains}{10} }, 1, 'slot count unchanged');
};

subtest 'slot cap deletes and recreates across targets' => sub {
  plan tests => 6;
  # Source 10 at cap (max 1) with an energy chain to 30 (30 has no
  # Trade Ministry but is still a valid legacy chain target; its
  # energy net sits at the common level, so the chain is not
  # desired).  Desired water to 20 (distance 400) has a different
  # target: delete + create.
  my ($cm, $out, $client, $state) = cargomaster_under(
    world => {
      planets => { 10 => 'Overlook', 20 => 'Secret', 30 => 'Third' },
      buildings => {
        10 => {
          103 => { name => 'Mine',           level => 3, url => '/mine' },
          104 => { name => 'Trade Ministry', level => 5, url => '/trade' },
        },
        20 => { 201 => { name => 'Trade Ministry', level => 5, url => '/trade' } },
        30 => {},
      },
      stats => { 103 => { building => { ore_hour => 300 } } },
      status => {
        10 => { water_hour => 400, energy_hour => 200, waste_hour => 0,
                food_hour => 0, ore_hour => 300, ore => { gold => 1000 } },
        20 => { water_hour => -600, energy_hour => 200, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => { gold => 500 } },
        30 => { water_hour => 0, energy_hour => 200, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => { gold => 100 } },
      },
      chains => {
        10 => [
          { id => 4242, body => { id => 30 }, resource_type => 'energy',
            resource_hour => 50, percent_transferred => 100, stalled => 0 },
        ],
      },
      max_chains => 1,
    },
    args => { update => 5 },
  );

  is(scalar $client->calls_for('delete_supply_chain'), 1, 'one delete frees the slot');
  my ($del) = $client->calls_for('delete_supply_chain');
  is_deeply([@$del[1..2]], [10, 4242], 'the off-target victim is deleted');
  is(scalar $client->calls_for('create_supply_chain'), 1, 'one create takes the slot');
  my ($cre) = $client->calls_for('create_supply_chain');
  is_deeply([@$cre[1..4]], [10, 20, 'water', 400],
            'recreated with the desired target and rate');
  is(scalar $client->calls_for('update_supply_chain'), 0, 'no update path taken');
  is(scalar @{ $state->{chains}{10} }, 1, 'slot count stays at the cap');
};

subtest 'instances are isolated' => sub {
  plan tests => 4;
  my ($ca, $oa) = cargomaster_under(
    world => { planets => { 10 => 'Alpha', 20 => 'Beta' } });
  my ($cb, $ob) = cargomaster_under(
    world => { planets => { 77 => 'Zeta' },
               buildings => { 77 => {} }, status => { 77 => {
                 water_hour => 0, energy_hour => 0, waste_hour => 0,
                 food_hour => 0, ore_hour => 0, ore => {} } },
               chains => {}, excavators => {} });

  $ca->run;
  $cb->run;
  ok($oa->find(qr/^Alpha:$/), 'first instance sees its own bodies');
  ok(!$ob->find(qr/^Alpha:$/), 'second instance never sees the first');
  ok($ob->find(qr/^Zeta:$/), 'second instance sees its own body');
  ok(!$oa->find(qr/^Zeta:$/), 'first instance never sees the second');
};

done_testing();
