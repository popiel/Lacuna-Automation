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
    20 => { water_hour => 500, energy_hour => 400, waste_hour => -200,
            food_hour => 0, ore_hour => 0,
            ore => { gold => 500, bauxite => 500 } },
  };
  my $excavators = $args{excavators} || {};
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
    max     => $args{max_chains} // 15,
  };
  my $client = FakeClient->new(
    buildings => $buildings,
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
                 max_supply_chains => $state->{max} };
      },
      create_supply_chain => sub {
        my ($self, $body_id, $target, $resource, $rate, $purpose, $missions) = @_;
        my $chain = { id => $state->{next_id}++, body => { id => $target },
                      resource_type => $resource, resource_hour => $rate,
                      percent_transferred => 100, stalled => 0 };
        push @{ $state->{chains}{$body_id} ||= [] }, $chain;
        return { supply_chains => [ map { {%$_} } @{ $state->{chains}{$body_id} } ],
                 max_supply_chains => $state->{max} };
      },
      update_supply_chain => sub {
        my ($self, $body_id, $chain_id, $resource, $rate) = @_;
        for my $chain (@{ $state->{chains}{$body_id} || [] }) {
          next unless $chain->{id} == $chain_id;
          $chain->{resource_type} = $resource if defined $resource;
          $chain->{resource_hour} = $rate if defined $rate;
        }
        return { supply_chains => [ map { {%$_} } @{ $state->{chains}{$body_id} || [] } ],
                 max_supply_chains => $state->{max} };
      },
      delete_supply_chain => sub {
        my ($self, $body_id, $chain_id) = @_;
        $state->{chains}{$body_id}
          = [ grep { $_->{id} != $chain_id } @{ $state->{chains}{$body_id} || [] } ];
        return { supply_chains => [ map { {%$_} } @{ $state->{chains}{$body_id} } ],
                 max_supply_chains => $state->{max} };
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
  plan tests => 28;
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

  # Overlook: water 1200 - 200 (chain, 100%); gold 150 (100 ore split + 50
  # excavator) - 50 (chain, 50%); bauxite 200; food scaled to food_hour.
  ok($out->find(qr/^  water:\s+native\s+1200\/h, after chains\s+1000\/h$/),
     'water native and after-chain on one line');
  ok($out->find(qr/^  energy:\s+native\s+800\/h, after chains\s+800\/h$/),
     'energy shown only as the category');
  ok($out->find(qr/^  waste:\s+native\s+60\/h, after chains\s+60\/h$/),
     'waste shown only as the category');
  ok($out->find(qr/^  ore:\s+native\s+350\/h, after chains\s+300\/h$/),
     'ore aggregate sums the type lines');
  ok($out->find(qr/^    gold:\s+native\s+150\/h, after chains\s+100\/h$/),
     'gold: density split of ore_hour plus excavator stream');
  ok($out->find(qr/^    bauxite:\s+native\s+200\/h, after chains\s+200\/h$/),
     'bauxite density share, untouched by chains');
  ok($out->find(qr/^  food:\s+native\s+300\/h, after chains\s+300\/h$/),
     'food aggregate matches the scaled producers');
  ok($out->find(qr/^    algae:\s+native\s+200\/h, after chains\s+200\/h$/),
     'algae from the Algae Cropper stats');
  ok($out->find(qr/^    wheat:\s+native\s+100\/h, after chains\s+100\/h$/),
     'wheat from the Wheat Farm stats');

  # Secret: water 500 + 200 incoming; no domestic ore (ore_hour 0) but a
  # p33 excavator stream at a flat 468.6/h per type plus the gold chain.
  ok($out->find(qr/^  water:\s+native\s+500\/h, after chains\s+700\/h$/),
     'incoming water chain adds to the target');
  ok($out->find(qr/^  waste:\s+native\s*-200\/h, after chains\s*-200\/h$/),
     'waste deficits print negative');
  ok($out->find(qr/^  ore:\s+native\s+937\/h, after chains\s+987\/h$/),
     'ore aggregate includes the p33 stream');
  ok($out->find(qr/^    gold:\s+native\s+469\/h, after chains\s+519\/h$/),
     'p33 excavator rates flatten to 468.6/h per type');
  ok($out->find(qr/^    bauxite:\s+native\s+469\/h, after chains\s+469\/h$/),
     'p33 bauxite has no chain inflow');
  ok($out->find(qr/^  food:\s+native\s+0\/h, after chains\s+0\/h$/),
     'empty food category still prints as zeros');

  # Type names are padded to the block's widest label so the rate
  # columns line up vertically.
  ok($out->find(qr/^    bauxite: native\s+200\/h, after chains\s+200\/h$/),
     'the longest type name sets the column');
  ok($out->find(qr/^    gold:\s{4}native\s+150\/h, after chains\s+100\/h$/),
     'shorter ore names are padded to the column');
  ok($out->find(qr/^    algae:\s{3}native\s+200\/h, after chains\s+200\/h$/),
     'food names share the ore type width');
  my @type_lines = grep { /^    \S/ } $out->lines;
  my @cols = map { index($_, 'native') } @type_lines;
  is(scalar(grep { $_ == $cols[0] } @cols), scalar @cols,
     'every type line starts its rates at the same column');

  # The non-producer Space Port was still scanned: producers are found
  # data-driven via stats, not by name.
  is(scalar $client->calls_for('building_stats_for_level'), 6,
     'every building was stat-scanned (data-driven producer detection)');
  my ($spaceport) = grep { $_->[2] == 105 } $client->calls_for('building_stats_for_level');
  ok($spaceport, 'the non-producer Space Port was scanned too');
  ok(! $out->find(qr/^    energy:/), 'no type lines under single-type categories');

  # No mutations in the default report-only run.
  is(scalar $client->calls_for('create_supply_chain'), 0, 'report-only: no creates');
  is(scalar $client->calls_for('update_supply_chain'), 0, 'report-only: no updates');
  is(scalar $client->calls_for('delete_supply_chain'), 0, 'report-only: no deletes');
};

subtest 'desired set quantizes, guards, and skips' => sub {
  plan tests => 8;
  my ($cm, $out, $client, $state, $desired) = cargomaster_under(
    world => {
      planets => { 10 => 'Overlook', 20 => 'Secret', 30 => 'Noseeum' },
      buildings => {
        10 => {
          101 => { name => 'Algae Cropper',  level => 1, url => '/algae' },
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

subtest 'mutation pass conforms chains' => sub {
  plan tests => 9;
  # Existing water chain 10->20 at 100 (desired 400: distance 300); no gold
  # chain (desired 100: distance 100, a create).  --update 5 does both.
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
  is_deeply([@$upd[1..4]], [10, 4242, 'water', 400], 'existing chain conformed to desired');
  is(scalar $client->calls_for('create_supply_chain'), 1, 'one create');
  my ($cre) = $client->calls_for('create_supply_chain');
  is_deeply([@$cre[1..6]], [10, 20, 'gold', 100, 'balance', []],
            'new chain created with balance purpose');
  is(scalar $client->calls_for('delete_supply_chain'), 0, 'no deletes needed');
  ok($out->find(qr/^updated chain 4242 to water at 400\/h on Overlook$/),
     'update reported');
  ok($out->find(qr/^created chain gold from Overlook to Secret at 100\/h$/),
     'create reported');
  is(scalar @{ $state->{chains}{10} }, 2, 'state holds both chains');
  is(($state->{chains}{10}[0]{resource_hour}), 400, 'water rate conformed in state');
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
  is_deeply([@$upd[1..4]], [10, 4242, 'water', 400],
            'the furthest-from-desired chain wins the one slot');
  is(scalar $client->calls_for('create_supply_chain'), 0,
     'the nearer gold create is deferred');
  is(scalar $client->calls_for('delete_supply_chain'), 0, 'no deletes');
};

subtest 'slot cap replaces a victim in place' => sub {
  plan tests => 5;
  # Source 10 is at its slot cap (max 1) holding a bauxite chain to 20
  # (not desired).  The desired water chain (distance 400) takes the slot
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
        10 => { water_hour => 400, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 300,
                ore => { gold => 1000, bauxite => 1000 } },
        20 => { water_hour => -600, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => { gold => 500, bauxite => 500 } },
      },
      chains => {
        10 => [
          { id => 4242, body => { id => 20 }, resource_type => 'bauxite',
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
  # Source 10 at cap (max 1) with a gold chain to 30 (30 has no Trade
  # Ministry but is still a valid legacy chain target).  Desired water to
  # 20 (distance 400) has a different target: delete + create.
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
        10 => { water_hour => 400, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 300, ore => { gold => 1000 } },
        20 => { water_hour => -600, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => { gold => 500 } },
        30 => { water_hour => 0, energy_hour => 0, waste_hour => 0,
                food_hour => 0, ore_hour => 0, ore => { gold => 100 } },
      },
      chains => {
        10 => [
          { id => 4242, body => { id => 30 }, resource_type => 'gold',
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
