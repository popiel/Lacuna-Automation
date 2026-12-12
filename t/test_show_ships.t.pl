use strict;
use warnings;

use Test::More;
use File::Basename qw(dirname);
use File::Spec;
use Cwd qw(abs_path);

my $script = abs_path(File::Spec->catfile(dirname(__FILE__), '..', 'show_ships.pl'));
unshift @INC, dirname($script);
require $script;

sub stamp {  # Lacuna format "day month year HH:MM:SS +0000"; month numeric
  my ($time) = @_;
  my @g = gmtime($time);
  return sprintf("%d %d %d %02d:%02d:%02d +0000", $g[3], $g[4] + 1, $g[5] + 1900, $g[2], $g[1], $g[0]);
}

subtest 'fmt_time' => sub {
  plan tests => 4;
  is(fmt_time(undef), '-', 'undef renders as dash');
  is(fmt_time(''), '-', 'empty renders as dash');
  is(fmt_time('not a timestamp'), '-', 'unparseable renders as dash');
  my $sample = stamp(1760000000);
  is(fmt_time($sample), Client::format_time(Client::parse_time($sample)), 'valid stamp renders');
};

subtest 'ship_eta' => sub {
  plan tests => 5;
  is(ship_eta({ task => 'Docked', date_arrives => stamp(time()) }), '-', 'docked has no ETA');
  is(ship_eta({ task => 'Orbiting' }), '-', 'orbiting has no ETA');
  my $arrives = stamp(time() + 3600);
  is(ship_eta({ task => 'Travelling', date_arrives => $arrives }),
     Client::format_time(Client::parse_time($arrives)), 'travelling ETA is date_arrives');
  my $available = stamp(time() + 7200);
  is(ship_eta({ task => 'Building', date_available => $available }),
     Client::format_time(Client::parse_time($available)), 'building ETA is date_available');
  is(ship_eta({ task => 'Travelling', date_arrives => 'garbage' }), '-', 'bad stamp dashes');
};

subtest 'ship_return' => sub {
  plan tests => 8;
  my $arrives   = stamp(time() + 3600);
  my $available = stamp(time() + 7200);
  my $trade_ship = {
    type => 'cargo_ship', task => 'Travelling',
    date_arrives => $arrives, date_available => $available,
  };
  my $non_trade = { %$trade_ship, type => 'scanner' };
  is(ship_return($non_trade), '-', 'non-trade ships never report return');
  is(ship_return({ %$trade_ship, task => 'Docked' }), '-', 'docked trade ship no return');
  is(ship_return({ %$trade_ship, task => 'Building' }), '-', 'building trade ship no return');
  is(ship_return($trade_ship),
     Client::format_time(Client::parse_time($available)),
     'trade ship returning home shows date_available');
  is(ship_return({ %$trade_ship, date_available => $arrives }), '-',
     'trade ship staying at destination (available == arrives) no return');
  is(ship_return({ %$trade_ship, date_available => stamp(time()) }), '-',
     'trade ship returning home already has no future return ETA');
  is(ship_return({ %$trade_ship, date_available => '' }), '-', 'missing available dashed');
  is(ship_return({ %$trade_ship, date_arrives => '' }), '-', 'missing arrives dashed');
};

subtest 'payload_items' => sub {
  plan tests => 5;
  is_deeply([payload_items({})], [], 'no payload key');
  is_deeply([payload_items({ payload => [] })], [], 'empty payload');
  is_deeply([payload_items({ payload => ['   ', '', undef] })], [], 'blank items dropped');
  is_deeply([payload_items({ payload => ['    1 Colony Ship (speed: 532, stealth: 0)', ' 1 water '] })],
            ['1 Colony Ship (speed: 532, stealth: 0)', '1 water'],
            'leading and trailing padding trimmed, internal commas kept');
  is_deeply([payload_items({ payload => ['1 water', '2 anthracite glyph', '1 Park (>= 1) plan'] })],
            ['1 water', '2 anthracite glyph', '1 Park (>= 1) plan'], 'items kept verbatim');
};

subtest 'task_label' => sub {
  plan tests => 7;
  is(task_label({ task => 'Docked' }), 'docked', 'docked lowercased');
  is(task_label({ task => 'Supply Chain' }), 'supply chain', 'multiword lowercased');
  is(task_label({ task => 'Waste Chain' }), 'waste chain', 'waste chain');
  is(task_label({ task => 'Waiting On Trade' }), 'waiting on trade', 'waiting on trade');
  is(task_label({ task => 'Travelling', payload => [] }), 'travelling', 'travelling empty');
  is(task_label({ task => 'Travelling', payload => ['1 water'] }), 'travelling (with cargo)',
     'travelling with cargo marked');
  is(task_label({ task => 'Building', payload => ['1 water'] }), 'building',
     'cargo marker only applies to travelling');
};

subtest 'render_ship_rows sorts and renders' => sub {
  plan tests => 8;
  my @lines = render_ship_rows([
    { id => 5, name => 'bravo', type_human => 'Dory', type => 'dory', speed => 100,
      hold_size => 400, task => 'Docked', payload => [], },
    { id => 9, name => 'Alpha', type_human => 'Probe', type => 'probe', speed => 500,
      hold_size => 0, task => 'Docked', payload => [], },
    { id => 3, name => 'Alpha', type_human => 'Probe', type => 'probe', speed => 500,
      hold_size => 0, task => 'Docked', payload => [], },
  ]);
  my $header = shift @lines;
  like($header, qr/\bNAME\b/, 'header has NAME');
  like($header, qr/\bTYPE\b/, 'header has TYPE');
  like($header, qr/\bSPEED\b/, 'header has SPEED');
  like($header, qr/\bSIZE\b/, 'header has SIZE');
  like($header, qr/\bTASK\b/, 'header has TASK');
  like($header, qr/\bETA\b/, 'header has ETA');
  like($header, qr/\bRETURN\b/, 'header has RETURN');
  my @names = map { /\S+\s+\S/; $_ } @lines;
  my @ship_rows = grep { !/^    / } @lines;
  like(join("\n", @lines), qr/\A.*Alpha.*\n.*Alpha.*\n.*bravo/s, 'ships sorted by name');
  my ($alpha3) = grep { /Alpha/ } @lines;
};

subtest 'render_ship_rows places payload on indented second line' => sub {
  plan tests => 4;
  my @lines = render_ship_rows([
    { id => 1, name => 'Hauler', type_human => 'Barge', type => 'barge', speed => 1,
      hold_size => 1, task => 'Travelling',
      payload => ['   1 water ', '1 energy', '    1 Colony Ship (speed: 532, stealth: 0)'],
      date_arrives => stamp(time() + 60), date_available => stamp(time() + 60), },
    { id => 2, name => 'Idle', type_human => 'Dory', type => 'dory', speed => 1,
      hold_size => 1, task => 'Docked', payload => [], },
  ]);
  my ($ship_idx) = grep { $lines[$_] =~ /Hauler/ } 0 .. $#lines;
  ok(defined $ship_idx, 'ship row present');
  my $cargo_line = $lines[$ship_idx + 1];
  like($cargo_line, qr/\A    /, 'cargo line indented');
  like($cargo_line,
       qr/\A    1 water, 1 energy, 1 Colony Ship \(speed: 532, stealth: 0\)\z/,
       'cargo comma-separated on one line, padding trimmed');
  my ($idle_idx) = grep { $lines[$_] =~ /Idle/ } 0 .. $#lines;
  my $after_idle = $lines[$idle_idx + 1] // '';
  unlike($after_idle, qr/\A    /, 'no cargo line when payload empty');
};

subtest 'render_ship_rows fallbacks and id tiebreak' => sub {
  plan tests => 6;
  my @lines = render_ship_rows([
    { id => 2, name => 'Same', type => 'dory', task => 'Docked' },
    { id => 1, name => 'Same', type_human => 'Dory', type => 'dory', task => 'Docked' },
    { id => 3, type => 'snark', task => 'Docked' },
  ]);
  shift @lines;
  my @ship_rows = grep { !/^    / } @lines;
  my @same = grep { /Same/ } @ship_rows;
  is(scalar @same, 2, 'both same-name ships render');
  like($same[0], qr/\bDory\b/, 'type_human preferred');
  unlike($same[0], qr/\bdory\b/, 'machine type not printed when type_human exists');
  my ($fallback_row) = grep { /snark/ } @ship_rows;
  like($fallback_row, qr/\bsnark\b/, 'machine type when type_human missing');
  like($fallback_row, qr/\s-\s+snark\s+/, 'missing name renders as dash');
  my $order = join("\n", @ship_rows);
  my $pos1 = index($order, 'Same Dory');
  my $pos2 = index($order, 'Same dory');
  ok($pos1 >= 0 && $pos2 >= 0 && $pos1 < $pos2, 'id breaks ties among same-name ships');
};

subtest 'render_planet sections' => sub {
  plan tests => 6;
  my @empty = render_planet('Alpha', { ships => [], _time => time() }, 1);
  like($empty[0], qr/\AAlpha: \(as of /, 'planet header with freshness');
  is($empty[1], '  (no ships)', 'no ships message');
  my @missing = render_planet('Beta', undef, 0);
  is($missing[0], 'Beta:', 'header without cache has no freshness stamp');
  is($missing[1], '  (no cached ship data)', 'no cached data message');
  my @one = render_planet('Gamma', { ships => [
    { id => 1, name => 'A', type => 'dory', task => 'Docked', payload => [] },
  ]}, 1);
  my $joined = join("\n", @one);
  like($joined, qr/1 ship/, 'one ship singular');
  my @two = render_planet('Delta', { ships => [
    { id => 1, name => 'A', type => 'dory', task => 'Docked', payload => [] },
    { id => 2, name => 'B', type => 'dory', task => 'Docked', payload => [] },
  ]}, 1);
  like(join("\n", @two), qr/2 ships/, 'two ships plural');
};

done_testing();
