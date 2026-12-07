#!/usr/bin/perl
use strict;
use warnings;

use Test::More;
use File::Basename qw(dirname);
use File::Spec;
use Cwd qw(abs_path);
use File::Temp qw(tempfile);

our $script;

BEGIN {
  $script = abs_path(File::Spec->catfile(dirname(__FILE__), '..', 'yardmaster.pl'));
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

sub new {
  my ($class, %args) = @_;
  return bless {
    calls      => [],
    planets    => $args{planets},
    buildings  => $args{buildings},
    ships      => $args{ships},
    queues     => $args{queues},
    buildables => $args{buildables},
    stores     => $args{stores},
    responses  => $args{responses} || {},
  }, $class;
}

sub calls { return $_[0]{calls} }

sub calls_for {
  my ($self, $method) = @_;
  return grep { $_->[0] eq $method } @{ $self->{calls} };
}

sub _override {
  my ($self, $method, @args) = @_;
  my $resp = $self->{responses}{$method};
  return unless $resp;
  return ref($resp) eq 'CODE' ? $resp->($self, @args) : $resp;
}

sub empire_status {
  my ($self) = @_;
  push @{ $self->{calls} }, ['empire_status'];
  my $resp = $self->_override('empire_status');
  return $resp if $resp;
  return { name => 'Test Empire', id => 1, planets => $self->{planets} };
}

sub find_building {
  my ($self, $body_id, $name) = @_;
  push @{ $self->{calls} }, ['find_building', $body_id, $name];
  my $bh = $self->{buildings}{$body_id};
  return unless $bh;
  my @found = map { { %{ $bh->{$_} }, id => $_ } }
              grep { ($bh->{$_}{name} || '') eq $name } keys %$bh;
  @found = sort { ($a->{level} || 0) <=> ($b->{level} || 0) } @found;
  return wantarray ? @found : ($found[-1] || undef);
}

sub port_all_ships {
  my ($self, $body_id) = @_;
  push @{ $self->{calls} }, ['port_all_ships', $body_id];
  my $resp = $self->_override('port_all_ships', $body_id);
  return $resp if $resp;
  return { ships => [ @{ $self->{ships}{$body_id} || [] } ] };
}

sub yard_queue {
  my ($self, $yard_id) = @_;
  push @{ $self->{calls} }, ['yard_queue', $yard_id];
  my $resp = $self->_override('yard_queue', $yard_id);
  return $resp if $resp;
  my $rows = $self->{queues}{$yard_id} || [];
  return { ships_building => [@$rows], number_of_ships_building => scalar @$rows };
}

sub yard_buildable {
  my ($self, $yard_id) = @_;
  push @{ $self->{calls} }, ['yard_buildable', $yard_id];
  my $resp = $self->_override('yard_buildable', $yard_id);
  return $resp if $resp;
  return { buildable => $self->{buildables}{$yard_id} || {} };
}

sub estimated_body_status {
  my ($self, $body_id) = @_;
  push @{ $self->{calls} }, ['estimated_body_status', $body_id];
  my $resp = $self->_override('estimated_body_status', $body_id);
  return $resp if $resp;
  return $self->{stores}{$body_id} ? { %{ $self->{stores}{$body_id} } } : undef;
}

sub body_status {
  my ($self, $body_id) = @_;
  push @{ $self->{calls} }, ['body_status', $body_id];
  my $resp = $self->_override('body_status', $body_id);
  return $resp if $resp;
  return $self->{stores}{$body_id} ? { %{ $self->{stores}{$body_id} } } : undef;
}

sub yard_build {
  my ($self, $yard_id, $type, $count) = @_;
  push @{ $self->{calls} }, ['yard_build', $yard_id, $type, $count];
  my $resp = $self->_override('yard_build', $yard_id, $type, $count);
  return $resp if $resp;
  return { ships_building => [] };
}

package main;

# --- world builder ------------------------------------------------------------
#
# The default world: two bodies (Alpha Base id 10, Beta Base id 20), three
# shipyards (102 level 3 and 103 level 2 on Alpha, 202 level 3 on Beta),
# no ships, empty yard queues, probe buildable everywhere, abundant
# stores.  Every knob can be overridden per test.

sub rpc_date {
  my $epoch = shift;
  my @t = gmtime($epoch);
  return sprintf("%02d %02d %04d %02d:%02d:%02d +0000",
                 $t[3], $t[4] + 1, $t[5] + 1900, $t[2], $t[1], $t[0]);
}

sub abundant_stores {
  return { map { ("${_}_stored" => 1_000_000_000) } qw(food ore water energy) };
}

my $PROBE_COST = { seconds => 3600, food => 100, water => 300, energy => 2000, ore => 1700 };

sub probe_entry {
  my (%args) = @_;
  return {
    can => exists $args{can} ? $args{can} : 1,
    (exists $args{can} && !$args{can}
      ? (reason => [1013, $args{reason} || 'You need a level 10 Trade Ministry.']) : ()),
    cost => $args{cost} || $PROBE_COST,
    attributes => { speed => 5000 },
  };
}

sub world_client {
  my (%args) = @_;
  my $probe = probe_entry;
  return FakeClient->new(
    planets   => $args{planets} || { 10 => 'Alpha Base', 20 => 'Beta Base' },
    buildings => $args{buildings} || {
      10 => {
        101 => { name => 'Space Port', level => 5, x => 1, y => 2, url => '/spaceport' },
        102 => { name => 'Shipyard',   level => 3, x => 3, y => 4, url => '/shipyard' },
        103 => { name => 'Shipyard',   level => 2, x => 5, y => 6, url => '/shipyard' },
      },
      20 => {
        201 => { name => 'Space Port', level => 4, x => 7, y => 8, url => '/spaceport' },
        202 => { name => 'Shipyard',   level => 3, x => 9, y => 10, url => '/shipyard' },
      },
    },
    ships      => $args{ships} || { 10 => [], 20 => [] },
    queues     => $args{queues} || {},
    buildables => $args{buildables} || {
      102 => { probe => $probe },
      103 => { probe => $probe },
      202 => { probe => $probe },
    },
    stores     => $args{stores} || { 10 => abundant_stores(), 20 => abundant_stores() },
    responses  => $args{responses} || {},
  );
}

sub ym {
  my (%args) = @_;
  my $client = delete $args{client} || world_client;
  my $out = delete $args{out} || FakeOut->new;
  return Yardmaster->new(
    client => $client,
    out    => $out,
    args   => {
      fleet_file     => delete $args{fleet_file},
      ships          => delete $args{ships} || [],
      bodies         => delete $args{bodies} || [],
      max_build_time => delete $args{max_build_time},
      noaction       => delete $args{noaction} || 0,
      %args,
    },
  );
}

# --- parse_duration -----------------------------------------------------------

subtest 'parse_duration' => sub {
  is(Yardmaster->parse_duration('45s'),        45,     'bare seconds');
  is(Yardmaster->parse_duration('30 seconds'), 30,    'spelled seconds');
  is(Yardmaster->parse_duration('90m'),        5400,   'minutes');
  is(Yardmaster->parse_duration('5 minutes'),   300,    'spelled minutes');
  is(Yardmaster->parse_duration('2h'),         7200,   'hours');
  is(Yardmaster->parse_duration('1 hour'),     3600,   'spelled hour');
  is(Yardmaster->parse_duration('1d'),         86400,  'days');
  is(Yardmaster->parse_duration('3 days'),     259200, 'spelled days');
  for my $bad ('', 'abc', '1.5h', 'h', '10x', '45') {
    ok(!eval { Yardmaster->parse_duration($bad); 1 }, "invalid '$bad' dies");
  }
  done_testing();
};

# --- parse_ship_spec ----------------------------------------------------------

subtest 'parse_ship_spec' => sub {
  my @cases = (
    ['probe=3',        'probe',     3],
    ['scow_fast=12',   'scow_fast', 12],
    [' dory = 4 ',     'dory',      4],
    ['snark3=0',       'snark3',    0],
  );
  for my $case (@cases) {
    my ($type, $count) = Yardmaster->parse_ship_spec($case->[0]);
    is($type,  $case->[1], "type from '$case->[0]'");
    is($count, $case->[2], "count from '$case->[0]'");
  }
  for my $bad ('probe', 'probe=x', '=3', '3dory=1', 'probe=', 'probe=-1') {
    ok(!eval { Yardmaster->parse_ship_spec($bad); 1 }, "invalid '$bad' dies");
  }
  done_testing();
};

# --- load_fleet ----------------------------------------------------------------

subtest 'load_fleet merges file and options' => sub {
  my ($fh, $file) = tempfile();
  print $fh '{"probe": 30, "dory": 10}';
  close $fh;

  my $fleet = ym(fleet_file => $file, ships => ['probe=3', 'snark=1'])->load_fleet;
  is($fleet->{probe},  3,  'option overrides file');
  is($fleet->{dory},   10, 'file entry kept');
  is($fleet->{snark},  1,  'option adds a type');
  is(scalar keys %$fleet, 3, 'no extra types');
  unlink $file;

  $fleet = ym(fleet_file => "t/nonexistent_fleet_$$.json", ships => ['probe=2'])->load_fleet;
  is($fleet->{probe}, 2, 'missing fleet file falls back to specs');

  ok(!eval { ym(fleet_file => "t/nonexistent_fleet_$$.json")->load_fleet; 1 },
     'no targets at all dies');

  ($fh, $file) = tempfile();
  print $fh '{oops';
  close $fh;
  ok(!eval { ym(fleet_file => $file)->load_fleet; 1 }, 'invalid JSON dies');
  unlink $file;

  ($fh, $file) = tempfile();
  print $fh '[1,2]';
  close $fh;
  ok(!eval { ym(fleet_file => $file)->load_fleet; 1 }, 'array fleet file dies');
  unlink $file;

  ($fh, $file) = tempfile();
  print $fh '{"probe": "many"}';
  close $fh;
  ok(!eval { ym(fleet_file => $file)->load_fleet; 1 }, 'non-numeric target dies');
  unlink $file;

  done_testing();
};

# --- resolve_bodies -------------------------------------------------------------

subtest 'resolve_bodies' => sub {
  is_deeply(ym()->resolve_bodies, [10, 20], 'default: all bodies sorted by name');
  is_deeply(ym(bodies => ['Alp'])->resolve_bodies, [10], 'pattern filter');
  is_deeply(ym(bodies => ['Base'])->resolve_bodies, [10, 20], 'one pattern can match several bodies');

  ok(!eval { ym(bodies => ['Nowhere'])->resolve_bodies; 1 }, 'pattern matching nothing dies');
  ok(!eval { ym(bodies => ['(unclosed'])->resolve_bodies; 1 }, 'invalid regex dies');

  my $out = FakeOut->new;
  my $client = world_client(responses => {
    empire_status => sub {
      LacunaRPCException->throw(code => 1010,
        text => 'You have already made the maximum number of requests');
    },
  });
  my $ym = ym(client => $client, out => $out);
  is($ym->resolve_bodies, undef, 'RPC failure returns undef');
  ok(scalar($out->find(qr/maximum number of requests/)), 'failure reported');

  done_testing();
};

# --- scan_bodies and fleet_counts ------------------------------------------------

subtest 'scan_bodies and fleet_counts' => sub {
  my $now = time();
  my $client = world_client(
    ships => {
      10 => [
        { id => 1, type => 'probe', task => 'Docked' },
        { id => 2, type => 'probe', task => 'Docked' },
        { id => 3, type => 'probe', task => 'Travelling' },
        { id => 4, type => 'probe', task => 'Building' },
        { id => 5, type => 'dory',  task => 'Docked' },
      ],
      20 => [
        { id => 6, type => 'probe', task => 'Docked' },
      ],
    },
    queues => {
      102 => [
        { type => 'probe', date_completed => rpc_date($now + 600) },
        { type => 'probe', date_completed => rpc_date($now + 1200) },
      ],
      103 => [
        { type => 'dory', quantity => 2, date_completed => rpc_date($now + 300) },
      ],
    },
  );
  my $ym = ym(client => $client, ships => ['probe=9', 'dory=9']);
  my $fleet = $ym->load_fleet;
  $ym->scan_bodies($ym->resolve_bodies);

  is(scalar keys %{ $ym->{body} }, 2, 'both bodies scanned');
  is($ym->{body}{10}{docks_free}, 5, 'docks: 2x5 port levels - 5 ship rows');
  is($ym->{body}{20}{docks_free}, 7, 'docks: 2x4 port levels - 1 ship row');
  ok(abs($ym->{yard}{102}{work_done} - ($now + 1200)) <= 1, 'work_done is latest queue completion');
  is($ym->{yard}{102}{queue_room}, 1, 'queue room: level 3 - 2 building');
  is($ym->{yard}{103}{queue_room}, 0, 'queue room: level 2 - 2 building (quantity)');
  is($ym->{skipped}, 0, 'nothing skipped');

  my $counts = $ym->fleet_counts($fleet);
  is($counts->{probe}{docked},   3, 'probe docked; travelling and building rows excluded');
  is($counts->{probe}{building}, 2, 'probe building from yard queues');
  is($counts->{probe}{have},     5, 'probe have');
  is($counts->{dory}{docked},    1, 'dory docked');
  is($counts->{dory}{building},  2, 'dory building; quantity // 1');
  is($counts->{dory}{have},     3, 'dory have');

  done_testing();
};

subtest 'scan_bodies skips bodies lacking port or yard' => sub {
  my $out = FakeOut->new(debug => 1);
  my $client = world_client(buildings => {
    10 => {
      101 => { name => 'Space Port', level => 5, x => 1, y => 2, url => '/spaceport' },
      102 => { name => 'Shipyard',   level => 3, x => 3, y => 4, url => '/shipyard' },
    },
    20 => {
      201 => { name => 'Space Port', level => 4, x => 7, y => 8, url => '/spaceport' },
    },
  });
  my $ym = ym(client => $client, out => $out, ships => ['probe=1']);
  $ym->scan_bodies($ym->resolve_bodies);
  is(scalar keys %{ $ym->{body} }, 1, 'body without a Shipyard not scanned');
  is($ym->{skipped}, 1, 'skipped counted');
  ok(scalar($out->find(qr/Beta Base: skipped/)), 'skip reported at debug level');
  done_testing();
};

# --- plan_builds ------------------------------------------------------------------

subtest 'plan_builds' => sub {
  my $now = time();
  my $probe = probe_entry;
  my $make_state = sub {
    my (%args) = @_;
    return {
      now        => $now,
      cutoff     => $now + ($args{cutoff} // 7200),
      body_names => { 10 => 'Alpha Base' },
      yards      => $args{yards},
      bodies     => $args{bodies}
        || { 10 => { docks_free => 10,
                     stores => { map { $_ => 1_000_000 } qw(food ore water energy) } } },
    };
  };
  my $make_yard = sub {
    my (%args) = @_;
    return {
      yard_id    => $args{yard_id} // 102,
      body_id    => $args{body_id} // 10,
      work_done  => $args{work_done} // $now,
      queue_room => $args{queue_room} // 5,
      buildable  => { probe => $probe },
    };
  };

  # A single open yard takes everything, completion stacking sequentially
  # (cutoff wide so it does not gate here).
  my ($assignments, $unmet) = Yardmaster->plan_builds(
    $make_state->(yards => [ $make_yard->() ], cutoff => 24 * 3600), 'probe', 3, $PROBE_COST);
  is($unmet, 0, 'no unmet with an open yard');
  is(scalar @$assignments, 1, 'one yard used');
  is($assignments->[0]{count}, 3, 'all three ships at the yard');
  is($assignments->[0]{completion}, $now + 3 * 3600, 'completion stacks sequentially');

  # Earliest completion wins; ties go to the first yard in list order.
  ($assignments, $unmet) = Yardmaster->plan_builds(
    $make_state->(yards => [ $make_yard->(yard_id => 102, queue_room => 1),
                              $make_yard->(yard_id => 103, work_done => $now + 3600) ]),
    'probe', 2, $PROBE_COST);
  is($unmet, 0, 'no unmet across two yards');
  is($assignments->[0]{yard_id}, 102, 'first ship at the free yard');
  is($assignments->[0]{count}, 1, 'yard 102 capped at its queue room');
  is($assignments->[1]{yard_id}, 103, 'overflow to the busier yard');

  # Dock room gates.
  ($assignments, $unmet) = Yardmaster->plan_builds(
    $make_state->(yards => [ $make_yard->() ], cutoff => 24 * 3600,
                  bodies => { 10 => { docks_free => 2,
                                      stores => { map { $_ => 1_000_000 } qw(food ore water energy) } } }),
    'probe', 5, $PROBE_COST);
  is($assignments->[0]{count}, 2, 'docks cap the assignment');
  is($unmet, 3, 'docks cap leaves a remainder');

  # Per-yard queue capacity gates.
  ($assignments, $unmet) = Yardmaster->plan_builds(
    $make_state->(yards => [ $make_yard->(queue_room => 2) ], cutoff => 24 * 3600),
    'probe', 5, $PROBE_COST);
  is($assignments->[0]{count}, 2, 'queue room caps the assignment');
  is($unmet, 3, 'queue room leaves a remainder');

  # Estimated stores gate, per resource.
  ($assignments, $unmet) = Yardmaster->plan_builds(
    $make_state->(yards => [ $make_yard->() ], cutoff => 24 * 3600,
                  bodies => { 10 => { docks_free => 10,
                                      stores => { food => 250, ore => 1_000_000,
                                                  water => 1_000_000, energy => 1_000_000 } } }),
    'probe', 5, $PROBE_COST);
  is($assignments->[0]{count}, 2, 'stores cap the assignment');
  is($unmet, 3, 'stores leave a remainder');

  # Store decrements are visible to the next type on the same body.
  my $shared = $make_state->(yards => [ $make_yard->() ], cutoff => 24 * 3600,
    bodies => { 10 => { docks_free => 10,
                        stores => { food => 250, ore => 1_000_000,
                                    water => 1_000_000, energy => 1_000_000 } } });
  Yardmaster->plan_builds($shared, 'probe', 2, $PROBE_COST);
  my ($none, $dory_unmet) = Yardmaster->plan_builds($shared, 'dory', 1, $PROBE_COST);
  is($dory_unmet, 1, 'later type sees decremented stores');
  is_deeply($none, [], 'nothing left for the later type');

  # The cutoff skips a buried yard; completion exactly at cutoff passes.
  ($assignments, $unmet) = Yardmaster->plan_builds(
    $make_state->(yards => [ $make_yard->(work_done => $now + 7200) ], cutoff => 7200),
    'probe', 1, $PROBE_COST);
  is_deeply($assignments, [], 'past-cutoff yard refused');
  is($unmet, 1, 'past-cutoff unmet');
  ($assignments, $unmet) = Yardmaster->plan_builds(
    $make_state->(yards => [ $make_yard->(work_done => $now + 3600) ], cutoff => 7200),
    'probe', 1, $PROBE_COST);
  is($unmet, 0, 'completion exactly at cutoff allowed');

  # A listed but unbuildable type stays unmet.
  my $blocked = probe_entry(can => 0, reason => 'You need a level 5 Munitions Lab.');
  ($assignments, $unmet) = Yardmaster->plan_builds(
    $make_state->(yards => [ { yard_id => 102, body_id => 10, work_done => $now,
                               queue_room => 5, buildable => { snark => $blocked } } ]),
    'snark', 2, {});
  is_deeply($assignments, [], 'unbuildable type assigns nothing');
  is($unmet, 2, 'unbuildable type stays unmet');

  # Zero need plans nothing.
  ($assignments, $unmet) = Yardmaster->plan_builds(
    $make_state->(yards => [ $make_yard->() ]), 'probe', 0, $PROBE_COST);
  is_deeply($assignments, [], 'no need, no assignments');
  is($unmet, 0, 'no need, no unmet');

  done_testing();
};

# --- blocking_reason ---------------------------------------------------------------

subtest 'blocking_reason' => sub {
  my $now = time();
  my $probe = probe_entry;
  my $open = { buildable => { probe => $probe }, queue_room => 5, work_done => $now };
  my $roomy = { docks_free => 10, stores => { map { $_ => 1_000_000 } qw(food ore water energy) } };
  my $state = { cutoff => $now + 7200 };

  is(Yardmaster->blocking_reason($open, $roomy, 'probe', $PROBE_COST, $state),
     undef, 'passing yard has no reason');
  is(Yardmaster->blocking_reason({ %$open, queue_room => 0 }, $roomy, 'probe', $PROBE_COST, $state),
     'queue full', 'queue full');
  is(Yardmaster->blocking_reason($open, { docks_free => 0, stores => $roomy->{stores} },
                                 'probe', $PROBE_COST, $state),
     'docks full', 'docks full');
  is(Yardmaster->blocking_reason($open,
       { docks_free => 10, stores => { %{ $roomy->{stores} }, food => 50 } },
       'probe', $PROBE_COST, $state),
     "can't afford (food)", "affordability names the short resource");
  is(Yardmaster->blocking_reason({ %$open, work_done => $now + 7200 }, $roomy,
                                 'probe', $PROBE_COST, $state),
     'past cutoff', 'past cutoff');

  my $blocked = probe_entry(can => 0, reason => 'You need a level 5 Munitions Lab.');
  is(Yardmaster->blocking_reason(
       { buildable => { snark => $blocked }, queue_room => 5, work_done => $now },
       $roomy, 'snark', {}, $state),
     'not buildable: You need a level 5 Munitions Lab.', 'unbuildable names the reason');
  is(Yardmaster->blocking_reason(
       { buildable => {}, queue_room => 5, work_done => $now }, $roomy, 'snark', {}, $state),
     'not buildable', 'type absent from the table is not buildable');

  done_testing();
};

# --- full runs ------------------------------------------------------------------------

subtest 'run with noaction plans without mutating' => sub {
  my $client = world_client;
  my $out = FakeOut->new;
  my $ym = ym(client => $client, out => $out, ships => ['probe=5'], noaction => 1);
  my $plan = $ym->run;

  is(scalar $client->calls_for('yard_build'), 0, 'no build calls in noaction');
  is(scalar $out->find(qr/would build 2 probe/), 2, 'two 2-ship plans reported');
  is(scalar $out->find(qr/would build 1 probe/), 1, 'one 1-ship plan reported');
  ok(scalar($out->find(qr/^Summary: built=0 failed=0 bodies=2 skipped=0/)), 'summary line');
  ok(scalar($out->find(qr/^probe\s+0\/5 docked=0 building=0/)), 'per-type line');

  is(scalar @$plan, 3, 'three assignments');
  my %by_yard = map { $_->{yard_id} => $_->{count} } @$plan;
  is_deeply(\%by_yard, { 102 => 2, 103 => 2, 202 => 1 }, 'greedy least-completion distribution');
  done_testing();
};

subtest 'run builds the planned batches' => sub {
  my $client = world_client;
  my $out = FakeOut->new;
  ym(client => $client, out => $out, ships => ['probe=5'])->run;

  my @builds = $client->calls_for('yard_build');
  is(scalar @builds, 3, 'one batch call per yard');
  is_deeply([ map { [ @{$_}[1 .. 3] ] } @builds ],
            [ [102, 'probe', 2], [103, 'probe', 2], [202, 'probe', 1] ],
            'batched per-yard builds in assignment order');
  ok(scalar($out->find(qr/^Summary: built=5 failed=0 bodies=2 skipped=0/)), 'summary counts builds');
  ok(scalar($out->find(qr/Alpha Base: built 2 probe at yard \(3,4\)/)), 'build reported with yard coordinates');
  ok(scalar($out->find(qr/Beta Base: built 1 probe at yard \(9,10\)/)), 'beta build reported');
  done_testing();
};

subtest 'run falls back to one ship when a batch fails' => sub {
  my $client = world_client(
    planets   => { 10 => 'Alpha Base' },
    buildings => { 10 => {
      101 => { name => 'Space Port', level => 5, x => 1, y => 2, url => '/spaceport' },
      102 => { name => 'Shipyard',   level => 3, x => 3, y => 4, url => '/shipyard' },
    } },
    responses => {
      yard_build => sub {
        my (undef, undef, undef, $count) = @_;
        LacunaRPCException->throw(code => 1013,
          text => 'You can only have 3 ships in the queue at this shipyard.')
          if $count > 1;
        return { ships_building => [] };
      },
    },
  );
  my $out = FakeOut->new;
  ym(client => $client, out => $out, ships => ['probe=2'])->run;

  my @builds = $client->calls_for('yard_build');
  is_deeply([ map { [ @{$_}[1 .. 3] ] } @builds ],
            [ [102, 'probe', 2], [102, 'probe', 1] ],
            'batch first, then single-ship fallback');
  ok(scalar($out->find(qr/^Summary: built=1 failed=0/)), 'fallback build counted');
  done_testing();
};

subtest 'run counts a failure when even the fallback dies' => sub {
  my $client = world_client(
    planets   => { 10 => 'Alpha Base' },
    buildings => { 10 => {
      101 => { name => 'Space Port', level => 5, x => 1, y => 2, url => '/spaceport' },
      102 => { name => 'Shipyard',   level => 3, x => 3, y => 4, url => '/shipyard' },
    } },
    responses => {
      yard_build => sub {
        LacunaRPCException->throw(code => 1009,
          text => 'You do not have 2 docks available at the Spaceport.');
      },
    },
  );
  my $out = FakeOut->new;
  ym(client => $client, out => $out, ships => ['probe=2'])->run;

  my @builds = $client->calls_for('yard_build');
  is(scalar @builds, 2, 'batch and retry both attempted');
  ok(scalar($out->find(qr/failed: You do not have 2 docks/)), 'failure reported with server text');
  ok(scalar($out->find(qr/^Summary: built=0 failed=1 bodies=1 skipped=0/)), 'failure counted');
  done_testing();
};

subtest 'run skips a body whose ship fetch fails' => sub {
  my $client = world_client(
    ships => {
      10 => [ { id => 1, type => 'probe', task => 'Docked' } ],
      20 => [],
    },
    responses => {
      port_all_ships => sub {
        my ($self, $body_id) = @_;
        LacunaRPCException->throw(code => 1010,
          text => 'You have already made the maximum number of requests')
          if $body_id == 20;
        return { ships => [ @{ $self->{ships}{$body_id} } ] };
      },
    },
  );
  my $out = FakeOut->new;
  ym(client => $client, out => $out, ships => ['probe=4'])->run;

  ok(scalar($out->find(qr/Beta Base: scan failed/)), 'scan failure reported');
  ok(scalar($out->find(qr/^Summary: built=3 failed=0 bodies=1 skipped=1/)),
     'one body scanned, one skipped, shortfall built there');
  my @builds = $client->calls_for('yard_build');
  is(scalar @builds, 2, 'only Alpha yards used');
  ok(!scalar(grep { $_->[1] == 202 } @builds), 'nothing built on the skipped body');
  done_testing();
};

subtest 'run honors --body patterns' => sub {
  my $client = world_client;
  my $out = FakeOut->new;
  ym(client => $client, out => $out, ships => ['probe=2'], bodies => ['Beta'])->run;

  is(scalar $client->calls_for('port_all_ships'), 1, 'only the matching body scanned');
  my @builds = $client->calls_for('yard_build');
  is_deeply([ map { [ @{$_}[1 .. 3] ] } @builds ], [ [202, 'probe', 2] ], 'built only on the Beta yard');
  ok(scalar($out->find(qr/^Summary: built=2 failed=0 bodies=1 skipped=0/)), 'summary reflects the filter');
  done_testing();
};

subtest 'run reports a type no yard lists' => sub {
  my $client = world_client;
  my $out = FakeOut->new;
  ym(client => $client, out => $out, ships => ['dud=5'])->run;

  ok(scalar($out->find(qr/dud: 5 unmet; not buildable on any managed yard, nothing planned/)),
     'unlisted type reported');
  is(scalar $client->calls_for('yard_build'), 0, 'nothing built');
  ok(scalar($out->find(qr/^Summary: built=0 failed=0/)), 'summary');
  done_testing();
};

subtest 'run reports a listed but unbuildable type with its reason' => sub {
  my $blocked = probe_entry(can => 0, reason => 'You need a level 5 Munitions Lab.');
  my $client = world_client(buildables => {
    102 => { snark => $blocked },
    103 => { snark => $blocked },
    202 => { snark => $blocked },
  });
  my $out = FakeOut->new;
  ym(client => $client, out => $out, ships => ['snark=5'])->run;

  ok(scalar($out->find(qr/snark: 5 unmet, no yard can build now \(Alpha Base: not buildable: You need a level 5 Munitions Lab\./)),
     'reason reported per body');
  is(scalar $client->calls_for('yard_build'), 0, 'nothing built');
  done_testing();
};

done_testing();
