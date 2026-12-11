use strict;
use warnings;

use Test::More;
use DBI;
use File::Basename qw(dirname);
use File::Path qw(make_path);
use File::Spec;
use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use POSIX qw(strftime);

our $script;

BEGIN {
  $script = abs_path(File::Spec->catfile(dirname(__FILE__), '..', 'missionary.pl'));
  unshift @INC, dirname($script);
}
require $script;

our ($noaction, $quiet, $missions_dir, $debug, $copies_goal, $copies_keep,
     $list_at, $stored_ttl, @exclude_body_names,
     $client, $empire_name, $essentia_floor, $transmute_cap, $sst_body_id,
     $current_body_name, $server_mission_dir, $server_lib_dir, $prioritized_specs,
     @ore_types, @food_types,
     $db_file, $star_db, $star_db_failed, $ingest_probe_star_cutoff,
     $rpc_cap, $mission_band_max, $churn_budget_floor, $fulfill_budget_floor,
     $churn_round_cap,
     %buildings_for, %mc_for, %trade_for, %transporter_for, %ports_for, %yards_for,
     %body_coords, %body_name, %glyph_halls_cache, %ships_by_body, %excluded,
     %missing_ship_reported, %run_tally, %line_emitted, %completed_on,
     %vended_objectives);

$noaction = 1;
$quiet    = 1;
$debug    = 0;

# No test should ever consult the real stars.db in the repo root.
sub reset_star_db {
  my ($path) = @_;
  $star_db = undef;
  $star_db_failed = 0;
  $db_file = defined($path) ? $path
           : File::Spec->catfile(tempdir(CLEANUP => 1), 'stars-missing.db');
}
reset_star_db();

subtest 'sanitize_title' => sub {
  plan tests => 5;
  is(sanitize_title('Tyleon Dig (part 1)'), 'Tyleon_Dig__part_1_', 'parens and spaces');
  is(sanitize_title("The Va\x{2019}lox of Tyleon"), 'The_Va_lox_of_Tyleon', 'curly apostrophe bytewise');
  is(sanitize_title('See(d) The Rainbow'), 'See_d__The_Rainbow', 'parens mid-title');
  is(sanitize_title('A-B.C 9'), 'A-B.C_9', 'dash and dot kept');
  is(sanitize_title(''), '', 'empty title');
};

subtest 'ship_type_from_display' => sub {
  plan tests => 4;
  is(ship_type_from_display('Cargo Ship'), 'cargo_ship', 'spaces to underscores');
  is(ship_type_from_display('Supply Pod4'), 'supply_pod4', 'digits kept');
  is(ship_type_from_display('Snark'), 'snark', 'single word');
  is(ship_type_from_display('Short Range Colony Ship'), 'short_range_colony_ship', 'multi word');
};

subtest 'lcot_letter' => sub {
  plan tests => 4;
  is(lcot_letter('Lost City of Tyleon (A)'), 'A', 'display name letter');
  is(lcot_letter('Lost City of Tyleon (I)'), 'I', 'display name letter I');
  is(lcot_letter('LCOTd'), 'D', 'plan_type letter');
  is(lcot_letter('Halls of Vrbansk'), undef, 'non-LCOT plan');
};

subtest 'parse_items objectives' => sub {
  plan tests => 9;
  my $items = parse_items([
    '10,000 essentia.',
    '50,000,000 happiness.',
    '5,000 gold',
    '1 anthracite glyph',
    '2 gold glyphs',
    '    3 Dory (speed >= 1, stealth >= 0, hold size >= 100, combat >= 0, berth >= 1)',
    '    1 Send Probe to Sol (123,-456).',
    '2 Halls of Vrbansk (>= 1) plans',
    '1 Lost City of Tyleon (A) (>= 1) plan',
  ]);
  is($items->{essentia}, 10000, 'essentia decommified');
  is($items->{happiness}, 50000000, 'happiness decommified');
  is($items->{resources}{gold}, 5000, 'resource line');
  is($items->{glyphs}{anthracite}, 1, 'glyph singular');
  is($items->{glyphs}{gold}, 2, 'glyph plural');
  is_deeply($items->{ships}, [{
    type => 'dory', quantity => 3, speed => 1, stealth => 0,
    hold_size => 100, combat => 0, berth_level => 1,
  }], 'ship objective with padded count');
  is_deeply($items->{fleet_movement}, [{
    ship_type => 'probe', target_name => 'Sol', x => 123, y => -456,
  }], 'fleet movement target');
  is_deeply($items->{plans}[0], {
    class_name => 'Halls of Vrbansk', level => 1, extra => 0, quantity => 2,
  }, 'plan objective');
  is_deeply($items->{plans}[1], {
    class_name => 'Lost City of Tyleon (A)', level => 1, extra => 0, quantity => 1,
  }, 'plan objective with parens in class name');
};

subtest 'parse_items rewards and extras' => sub {
  plan tests => 6;
  my $items = parse_items([
    '1 Lost City of Tyleon (A) level 1 plan',
    '    1 Snark (speed: 500, stealth: 250, hold size: 0, combat: 100, berth: 1)',
    '1 Halls of Vrbansk level 1+1 plan',
    '2 Supply Pod4 (speed >= 10, stealth >= 0, hold size >= 1,000, combat >= 0, berth >= 1)',
    '    2 Send Surveyor to ZZ9 Plural Z Alpha (-500,750).',
  ]);
  is_deeply($items->{plans}[0], {
    class_name => 'Lost City of Tyleon (A)', level => 1, extra => 0, quantity => 1,
  }, 'plan reward');
  is_deeply($items->{ships}[0], {
    type => 'snark', quantity => 1, speed => 500, stealth => 250,
    hold_size => 0, combat => 100, berth_level => 1,
  }, 'ship reward with colons');
  is_deeply($items->{plans}[1], {
    class_name => 'Halls of Vrbansk', level => 1, extra => 1, quantity => 1,
  }, 'plan reward with extra build level');
  is_deeply($items->{ships}[1], {
    type => 'supply_pod4', quantity => 2, speed => 10, stealth => 0,
    hold_size => 1000, combat => 0, berth_level => 1,
  }, 'ship objective commified stats and digits in display name');
  is_deeply($items->{fleet_movement}[0], {
    ship_type => 'surveyor', target_name => 'ZZ9 Plural Z Alpha', x => -500, y => 750,
  }, 'negative fleet movement coords');
  is(scalar @{$items->{fleet_movement}}, 1, 'consolidated identical movements are one requirement');
};

subtest 'parse_items ignores junk' => sub {
  plan tests => 2;
  my $items = parse_items([undef, '', '  ', 'Some Description Text', '10,000 essentia.']);
  is($items->{essentia}, 10000, 'only the parseable line counts');
  is(scalar @{$items->{ships}}, 0, 'no ships from prose');
};

subtest 'record_instance' => sub {
  plan tests => 13;
  my $dir = tempdir(CLEANUP => 1);
  my $mission = {
    id => 42, name => 'Tyleon Dig (part 1)',
    description => 'dig',
    objectives => ['9x Send Probe'], rewards => ['1 thing'],
    max_university_level => 10, date_posted => 'x',
  };
  my $rec = record_instance($dir, $mission, 1, 10);
  my $path = File::Spec->catfile($dir, 'Tyleon_Dig__part_1_', '42.json');
  ok(-f $path, 'sanitized title directory and id file');
  is($rec->{status}, 'active', 'fresh record active');
  is($rec->{first_seen}, $rec->{last_seen}, 'first and last seen equal');
  ok($rec->{first_seen_epoch}, 'epoch bookkeeping');
  is($rec->{seen_on}{1}{10}, $rec->{last_seen}, 'vending recorded');
  is(scalar @{$rec->{actions}}, 0, 'empty actions');

  my $first = $rec->{first_seen};
  $rec->{actions} = [{ time => 't', action => 'send', params => {}, result => 'ok' }];
  write_json_file($path, $rec);
  my $rec2 = record_instance($dir, $mission, 2, 20);
  is($rec2->{first_seen}, $first, 'first_seen preserved on merge');
  is(scalar @{$rec2->{actions}}, 1, 'actions preserved on merge');
  ok(exists $rec2->{seen_on}{2}{20}, 'second building recorded');
  ok(exists $rec2->{seen_on}{1}{10}, 'first building preserved');

  $rec2->{status} = 'completed';
  write_json_file($path, $rec2);
  my $rec3 = record_instance($dir, $mission, 1, 10);
  is($rec3->{status}, 'completed', 'completed is terminal');

  $rec3->{status} = 'no_longer_listed';
  write_json_file($path, $rec3);
  my $rec4 = record_instance($dir, $mission, 1, 10);
  is($rec4->{status}, 'active', 're-vend revives a no_longer_listed record');
  is($rec4->{status_evidence}, 'revend', 're-vend evidence recorded');
};

subtest 'retire_missing_instances' => sub {
  plan tests => 9;
  my $rec_active = {
    id => 1, name => 'One', status => 'active',
    seen_on => { 100 => { 10 => 't' } }, first_seen_epoch => time(),
  };
  my $rec_gone = {
    id => 2, name => 'Two', status => 'active',
    seen_on => { 100 => { 10 => 't' } }, first_seen_epoch => time(),
  };
  my $rec_both = {
    id => 3, name => 'Three', status => 'active',
    seen_on => { 100 => { 10 => 't', 20 => 't' } }, first_seen_epoch => time(),
  };
  my $rec_done = {
    id => 4, name => 'Four', status => 'completed',
    seen_on => { 100 => { 10 => 't' } },
  };
  my @records = ($rec_active, $rec_gone, $rec_both, $rec_done);
  my @retired = retire_missing_instances(\@records, { 10 => [1, 3, 5], 20 => [3] }, time());
  is(scalar @retired, 1, 'only the fully-missing instance retires');
  is($rec_gone->{status}, 'no_longer_listed', 'gone instance retired');
  like($rec_gone->{status_evidence}, qr/^list_diff/, 'evidence recorded');
  is($rec_active->{status}, 'active', 'still-listed instance untouched');
  is($rec_both->{status}, 'active', 'instance listed on one building survives');
  is($rec_done->{status}, 'completed', 'completed records never retire');

  my @retired2 = retire_missing_instances(\@records, { 10 => [1, 3, 5], 20 => [] }, time());
  is(scalar @retired2, 0, 'no retirement without evidence from every vending building');

  $rec_both->{seen_on} = { 100 => { 20 => 't' } };
  @retired2 = retire_missing_instances(\@records, { 10 => [1, 3, 5], 20 => [] }, time());
  is(scalar @retired2, 1, 'retires when all vending buildings drop it');
  is($rec_both->{status_hint}, 'likely_sniped', 'sniped hint for young postings');
};

subtest 'infer_status_hint' => sub {
  plan tests => 3;
  my $old = {
    id => 9, name => 'Old', status => 'active',
    seen_on => { 100 => { 10 => 't' } },
    first_seen_epoch => time() - 80 * 3600,
  };
  my @retired = retire_missing_instances([$old], { 10 => [] }, time());
  is($retired[0]{status_hint}, 'likely_72h_expiry', 'old posting hints expiry');

  my $recent = {
    id => 10, name => 'Old', status => 'active',
    seen_on => { 100 => { 10 => 't' } }, first_seen_epoch => time(),
  };
  @retired = retire_missing_instances([$recent], { 10 => [] }, time());
  is($retired[0]{status_hint}, 'likely_sniped', 'no completed twin falls back to sniped');

  $recent = {
    id => 12, name => 'Old', status => 'active',
    seen_on => { 100 => { 10 => 't' } }, first_seen_epoch => time(),
  };
  my $twin = { id => 11, name => 'Old', status => 'completed' };
  @retired = retire_missing_instances([$recent, $twin], { 10 => [] }, time());
  is($retired[0]{status_hint}, 'title_completed_by_us_recently', 'completed twin hints supersession');
};

subtest 'union_needed' => sub {
  plan tests => 7;
  my $a = parse_items(['10,000 essentia.', '5,000 gold', '1 anthracite glyph']);
  my $b = parse_items(['100 essentia.', '2 gold', '2 gold glyphs']);
  my $c = parse_items(['50,000,000 happiness.']);
  my $needed = union_needed($a, $b, $c);
  is($needed->{essentia}, 10000, 'essentia unions at the max');
  is($needed->{happiness}, 50000000, 'happiness unions at the max');
  is($needed->{resources}{gold}, 5002, 'resources sum');
  is($needed->{glyphs}{anthracite}, 1, 'glyph types union');
  is($needed->{glyphs}{gold}, 2, 'glyph types union again');
  is(scalar @{$needed->{ships}}, 0, 'no ships');
  is(scalar @{$needed->{plans}}, 0, 'no plans');
};

subtest 'classify_rewards' => sub {
  plan tests => 10;
  my $needed = union_needed(
    parse_items(['5,000 gold', '2,000 cheese', '1 gypsum glyph',
                 '    8 Scow (speed >= 1, stealth >= 0, hold size >= 100, combat >= 0, berth >= 1)',
                 '2 Halls of Vrbansk (>= 1) plans']),
    parse_items(['100 essentia.']),
  );
  my ($class, $letter, $reason);

  ($class, $letter, $reason) = classify_rewards(parse_items(['1 Lost City of Tyleon (D) level 1 plan']), $needed);
  is($class, 'lcot', 'LCOT reward classifies lcot');
  is($letter, 'D', 'LCOT letter extracted');
  is($reason, 'LCOT plan D', 'LCOT reason');

  ($class, undef, $reason) = classify_rewards(parse_items(['1,000 gold']), $needed);
  is($class, 'useful', 'needed resource is useful');

  ($class, undef, $reason) = classify_rewards(parse_items(['3,000 lapis']), $needed);
  is($class, 'useless', 'unneeded resource is useless');

  ($class, undef, $reason) = classify_rewards(
    parse_items(['    1 Scow (speed: 10, stealth: 0, hold size: 100, combat: 0, berth: 1)']), $needed);
  is($class, 'useful', 'ship meeting a needed minimum is useful');

  ($class, undef, $reason) = classify_rewards(
    parse_items(['    1 Scow (speed: 10, stealth: 0, hold size: 50, combat: 0, berth: 1)']), $needed);
  is($class, 'useless', 'ship below a needed hold minimum is useless');

  ($class, undef, $reason) = classify_rewards(parse_items(['1 Halls of Vrbansk level 1 plan']), $needed);
  is($class, 'useful', 'plan matching a needed class is useful');

  ($class, undef, $reason) = classify_rewards(parse_items(['1 Halls of Vrbansk level 1+1 plan']), $needed);
  is($class, 'useful', 'plan exceeding a needed level is useful');

  ($class, undef, $reason) = classify_rewards(parse_items(['1 Sand level 5 plan']), $needed);
  is($class, 'useless', 'unneeded plan class is useless');
};

subtest 'should_skip' => sub {
  plan tests => 7;
  my $needed = union_needed(parse_items(['5,000 gold']));
  my ($class) = classify_rewards(parse_items(['1 Lost City of Tyleon (A) level 1 plan']), $needed);
  ok(!should_skip($class, parse_items(['1 Lost City of Tyleon (A) level 1 plan']), parse_items([])),
     'lcot missions are never skipped');

  my $rewards   = parse_items(['5,000 gold']);
  my $objectives = parse_items(['1,000 gold']);
  ($class) = classify_rewards($rewards, $needed);
  ok(!should_skip($class, $rewards, $objectives), 'useful missions are never skipped');

  $rewards = parse_items(['200 lapis']);
  ($class) = classify_rewards($rewards, $needed);
  ok(should_skip($class, $rewards, parse_items(['500 lapis'])),
     'pure-resource mission returning less than it takes is skipped');

  $rewards = parse_items(['200 lapis']);
  ($class) = classify_rewards($rewards, $needed);
  ok(!should_skip($class, $rewards, parse_items(['100 lapis', '1 rutile glyph'])),
     'glyph rewards are standalone value, not skipped');

  $rewards = parse_items([]);
  ($class) = classify_rewards($rewards, $needed);
  ok(should_skip($class, $rewards, parse_items(['100 lapis'])), 'empty rewards are skipped');

  $rewards = parse_items(['2,000 lapis']);
  ($class) = classify_rewards($rewards, $needed);
  ok(!should_skip($class, $rewards, parse_items(['1,000 lapis'])),
     'pure-resource mission that returns more than it takes is kept');

  $rewards = parse_items(['2,000 lapis']);
  my $objs = parse_items(['5,000 lapis', '100 essentia.']);
  ($class) = classify_rewards($rewards, $needed);
  ok(should_skip($class, $rewards, $objs), 'essentia drain with no valuable reward is skipped');
};

subtest 'holdings, sellable, outstanding' => sub {
  plan tests => 10;
  my $plan_lists = {
    573252 => { plans => [ { plan_type => 'LCOTa', quantity => 2 },
                           { plan_type => 'HallsOfVrbansk', quantity => 1 } ] },
    577083 => { plans => [ { plan_type => 'LCOTa', quantity => 3 },
                           { plan_type => 'lcoti', quantity => 1 } ] },
    785996 => { plans => [ { plan_type => 'LCOTA', quantity => 6 } ] },
  };
  my $holdings = lcot_holdings_from_plans($plan_lists);
  is($holdings->{A}, 11, 'case-insensitive LCOTa sums across bodies');
  is($holdings->{I}, 1, 'lowercase plan_type counts');
  is(scalar keys %$holdings, 2, 'non-LCOT plans ignored');

  add_listed_holdings($holdings, parse_items(['1 Lost City of Tyleon (A) level 1 plan'])->{plans});
  is($holdings->{A}, 12, 'SST-listed copies count as ours');

  my $sellable = sellable_copies($holdings, { A => 1 }, 6);
  is($sellable->{A}, 5, 'sellable = holdings - listed - keep');
  ok(!exists $sellable->{I}, 'letters at or below keep are not sellable');

  $sellable = sellable_copies($holdings, { A => 1 }, 20);
  is(scalar keys %$sellable, 0, 'nothing sellable when keep exceeds holdings');

  my @outstanding = outstanding_letters($holdings, 9);
  ok(!grep { $_ eq 'A' } @outstanding, 'letter A at goal is not outstanding');
  ok(grep { $_ eq 'I' } @outstanding, 'letter I below goal is outstanding');
  ok(grep { $_ eq 'B' } @outstanding, 'never-seen letters are outstanding');
};

subtest 'compute_essentia_floor' => sub {
  plan tests => 2;
  is(compute_essentia_floor({ essentia => 100 }, 20), 110, 'floor raised above the objective');
  is(compute_essentia_floor({ essentia => 0 }, 20), 20, 'base floor with no essentia need');
};

sub ship {
  my (%args) = @_;
  return {
    id => delete($args{id}) // 1, name => delete($args{name}) // 'Ship',
    type => delete($args{type}) // 'scow', task => delete($args{task}) // 'Docked',
    speed => delete($args{speed}) // 100, stealth => delete($args{stealth}) // 0,
    hold_size => delete($args{hold}) // 1000, combat => delete($args{combat}) // 0,
    berth_level => delete($args{berth}) // 1, %args,
  };
}

subtest 'mirror_consume' => sub {
  plan tests => 10;
  my @ships = (
    ship(id => 1, name => 'Alpha', hold => 400000),
    ship(id => 2, name => 'Bravo', hold => 40000),
    ship(id => 3, name => 'Caret', hold => 350000),
  );
  my $result = mirror_consume(\@ships, [{ type => 'scow', quantity => 2, hold_size => 40000 }], 'name');
  ok($result->{pass}, 'two scows available');
  is_deeply($result->{ids}, [1, 2], 'alphabetical name order with rows cap');

  $result = mirror_consume(\@ships, [{ type => 'scow', quantity => 2, hold_size => 40000 }], 'stats');
  is_deeply($result->{ids}, [2, 3], 'stat order picks the least qualified first');

  $result = mirror_consume(\@ships, [{ type => 'scow', quantity => 4, hold_size => 40000 }], 'name');
  ok(!$result->{pass}, 'shortfall fails');
  like($result->{messages}[0], qr/^Need 4 of scow/, 'shortfall message');

  my @mixed = (ship(id => 1, name => 'Docked1'), ship(id => 2, name => 'Flying1', task => 'Travelling'));
  $result = mirror_consume(\@mixed, [{ type => 'scow', quantity => 2 }], 'name');
  ok(!$result->{pass}, 'travelling ships are not candidates');

  my @specs = (
    { type => 'scow', quantity => 2, hold_size => 100 },
    { type => 'scow', quantity => 1, hold_size => 300 },
  );
  my @pool = (
    ship(id => 1, name => 'D1', hold => 100),
    ship(id => 2, name => 'D2', hold => 200),
    ship(id => 3, name => 'D3', hold => 300),
  );
  $result = mirror_consume(\@pool, \@specs, 'name');
  ok($result->{pass}, 'multi-spec pass');
  is_deeply([sort { $a <=> $b } @{$result->{ids}}], [1, 2, 3], 'no ship used for two specs');

  my @tight = (
    ship(id => 1, name => 'Alpha', hold => 400000),
    ship(id => 2, name => 'Small', hold => 40000),
  );
  $result = mirror_consume(\@tight, [
    { type => 'scow', quantity => 1, hold_size => 40000 },
    { type => 'scow', quantity => 1, hold_size => 150000 },
  ], 'name');
  is_deeply([sort { $a <=> $b } @{$result->{ids}}], [1, 2], 'tightest spec assigned first');

  my @merged = (
    { type => 'scow', quantity => 1, hold_size => 100 },
    { type => 'scow', quantity => 2, hold_size => 100 },
  );
  is_deeply(merge_specs(\@merged), [{ type => 'scow', quantity => 3, hold_size => 100 }],
            'identical specs merge quantities');
};

subtest 'scheme names' => sub {
  plan tests => 4;
  is(scheme_name('zzm', ship(hold => 150000, speed => 200)),
     'zzm h0150000 s000200 t00000 c0000 b01', 'keeper name format');
  is(scheme_name('aam', ship(hold => 4000, speed => 200)),
     'aam h0004000 s000200 t00000 c0000 b01', 'sacrifice name format');
  ok(is_scheme_name('zzm h0150000 s000200 t00000 c0000 b01'), 'scheme name recognized');
  ok(!is_scheme_name('Scow 7'), 'ordinary name not recognized');
};

subtest 'choose_rename_plan' => sub {
  plan tests => 12;
  my @ships = (
    ship(id => 1, name => 'B1', hold => 400000),
    ship(id => 2, name => 'W1', hold => 40000),
  );
  my $plan = choose_rename_plan(\@ships, [{ type => 'scow', quantity => 1, hold_size => 40000 }]);
  is($plan->{needed}, 1, 'one rename settles the tie case');
  is($plan->{mode}, 'keep', 'ties prefer the keep plan');
  is($plan->{renames}{1}, 'zzm h0400000 s000100 t00000 c0000 b01', 'keeper renamed by absolute stats');

  my @cascade = (
    (map { ship(id => $_, name => "Keeper $_", hold => 200000 + $_ * 50000) } 1 .. 6),
    ship(id => 7, name => 'W1', hold => 40000),
    ship(id => 8, name => 'W2', hold => 41000),
  );
  $plan = choose_rename_plan(\@cascade, [{ type => 'scow', quantity => 2, hold_size => 40000 }]);
  is($plan->{mode}, 'consume', 'many keepers ahead of few lesser ships: consume plan wins');
  is($plan->{needed}, 2, 'consume plan renames only the two sacrifices');
  is_deeply([sort keys %{$plan->{renames}}], [7, 8], 'sacrifices renamed, keepers untouched');

  my @aligned = (
    ship(id => 1, name => 'aam h0004000 s000100 t00000 c0000 b01', hold => 40000),
    ship(id => 2, name => 'zzm h0400000 s000100 t00000 c0000 b01', hold => 400000),
  );
  $plan = choose_rename_plan(\@aligned, [{ type => 'scow', quantity => 1, hold_size => 40000 }]);
  is($plan->{needed}, 0, 'already-aligned fleet needs no renames');

  my @short = (ship(id => 1, name => 'Only1', hold => 400000));
  $plan = choose_rename_plan(\@short, [{ type => 'scow', quantity => 2, hold_size => 40000 }]);
  is($plan->{needed}, 0, 'unfulfillable ship count means no renames');

  my @keeper_scheme = (
    ship(id => 1, name => 'zzm h0400000 s000100 t00000 c0000 b01', hold => 400000),
    ship(id => 2, name => 'W1', hold => 40000),
    ship(id => 3, name => 'W2', hold => 41000),
  );
  $plan = choose_rename_plan(\@keeper_scheme, [{ type => 'scow', quantity => 2, hold_size => 40000 }]);
  is($plan->{needed}, 0, 'scheme-named keeper already sorts last');

  my @handnamed = (
    ship(id => 1, name => 'B1', hold => 400000),
    ship(id => 2, name => 'Zzzz Guardian', hold => 40000),
  );
  $plan = choose_rename_plan(\@handnamed, [{ type => 'scow', quantity => 1, hold_size => 40000 }]);
  is($plan->{needed}, 1, 'hand-named late ship settles with one rename');
  is($plan->{mode}, 'consume', 'keep cannot sort past zzz, so the plan switches direction');
  is_deeply($plan->{renames}, { 2 => 'aam h0040000 s000100 t00000 c0000 b01' },
            'the lesser ship itself is renamed early and consumed');
};

subtest 'simulate_rename_plan idempotence' => sub {
  plan tests => 4;
  my @ships = (
    ship(id => 1, name => 'zzm h0400000 s000100 t00000 c0000 b01', hold => 400000),
    ship(id => 2, name => 'W1', hold => 40000),
    ship(id => 3, name => 'B3', hold => 500000),
  );
  my $result = simulate_rename_plan(\@ships, [{ type => 'scow', quantity => 2, hold_size => 40000 }], 'keep');
  ok($result->{feasible}, 'keep plan settles');
  is_deeply($result->{renames}, { 3 => 'zzm h0500000 s000100 t00000 c0000 b01' },
            'renames only the non-scheme keeper, stat-based and stable');

  my @settled = map {
    $_->{id} == 3 ? { %{$_}, name => 'zzm h0500000 s000100 t00000 c0000 b01' } : $_
  } @ships;
  $result = simulate_rename_plan(\@settled, [{ type => 'scow', quantity => 2, hold_size => 40000 }], 'keep');
  ok($result->{feasible}, 'settled fleet is feasible');
  is(scalar keys %{$result->{renames}}, 0, 'settled fleet yields no further renames');
};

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

sub calls { return $_[0]->{calls} }

sub calls_for {
  my ($self, $method) = @_;
  return grep { $_->[0] eq $method } @{$self->{calls}};
}

sub call {
  my $self = shift;
  my $api = shift;
  my $method = shift;
  push @{$self->{calls}}, ["$api/$method", @_];
  my $resp = $self->{responses}{"$api/$method"};
  return ref($resp) eq 'CODE' ? $resp->($self, @_) : $resp;
}

sub find_building {
  my ($self, $body_id, $name) = @_;
  my $bh = $self->{buildings}{$body_id};
  return wantarray ? () : undef unless $bh;
  my @found = sort { $a->{level} <=> $b->{level} }
              map { { %{$bh->{$_}}, id => $_ } }
              grep { $bh->{$_}{name} eq $name } keys %$bh;
  return wantarray ? @found : ($found[-1] || undef);
}

sub AUTOLOAD {
  my $self = shift;
  my $method = $AUTOLOAD;
  $method =~ s/.*:://;
  return if $method eq 'DESTROY';
  push @{$self->{calls}}, [$method, @_];
  my $resp = $self->{responses}{$method};
  return ref($resp) eq 'CODE' ? $resp->($self, @_) : $resp;
}

package main;

sub future_stamp {
  my $time = shift;
  my @g = gmtime($time);
  return sprintf("%d %d %d %02d:%02d:%02d +0000", $g[3], $g[4] + 1, $g[5] + 1900, $g[2], $g[1], $g[0]);
}

subtest 'online flow with FakeClient' => sub {
  plan tests => 20;
  my $dir = tempdir(CLEANUP => 1);
  my $saved_dir      = $missions_dir;
  my $saved_noaction = $noaction;
  my $saved_quiet    = $quiet;
  my $saved_missions = $server_mission_dir;
  $missions_dir = $dir;
  $server_mission_dir = tempdir(CLEANUP => 1);
  $noaction     = 0;
  $quiet        = 1;
  %mc_for = %trade_for = %transporter_for = ();
  %ports_for = ();
  %yards_for = ();
  %body_coords = ();
  $sst_body_id = undef;

  my %buildings = (
    1 => {
      100 => { name => 'Mission Command',  level => 3 },
      101 => { name => 'Trade Ministry',   level => 5 },
      102 => { name => 'Space Port',       level => 10 },
      103 => { name => 'Shipyard',         level => 5 },
    },
    2 => {
      200 => { name => 'Mission Command',  level => 2 },
      201 => { name => 'Trade Ministry',   level => 4 },
      202 => { name => 'Space Port',       level => 8 },
    },
  );
  my $lcot_mission = {
    id => 7, name => 'Tyleon Water Glyph', description => 'x',
    objectives => [ '    1 Send Probe to Sol (10,-20).' ],
    rewards => [ '1 Lost City of Tyleon (G) level 1 plan' ],
    max_university_level => 10, date_posted => 'y',
  };
  my $junk_mission = {
    id => 8, name => 'Toll Booth', description => 'x',
    objectives => [ '100 gold' ],
    rewards => [ '100 lapis' ],
    max_university_level => 20, date_posted => 'y',
  };
  my $status = {
    name => 'TestEmpire', id => 46, essentia => 500,
    planets => { 1 => 'Alpha', 2 => 'Beta' },
    bodies => { colonies => [
      { empire_id => 46, x => 10,  y => -20, name => 'Alpha' },
      { empire_id => 46, x => 900, y => 900, name => 'Beta' },
    ] },
  };
  $client = FakeClient->new(
    buildings => \%buildings,
    responses => {
      empire_status => $status,
      body_buildings => sub {
        my ($self, $body_id) = @_;
        return { buildings => $self->{buildings}{$body_id} };
      },
      body_plans => { plans => [] },
      body_status => { happiness => 1000 },
      port_all_ships => sub {
        my ($self, $body_id) = @_;
        return { ships => $body_id == 2
                 ? [ { id => 55, name => 'Probe', type => 'probe', task => 'Docked',
                       speed => 100, stealth => 0, hold_size => 0, combat => 0, berth_level => 1 } ]
                 : [] };
      },
      yard_buildable => { buildable => {} },
      mission_list => { missions => [ $lcot_mission, $junk_mission ] },
      mission_skip => { status => {} },
      mission_complete => { status => {} },
      send_ship => { ship => { id => 55, date_arrives => future_stamp(time() + 7200) } },
      'trade/get_stored_resources' => { resources => {} },
    },
  );

  my @body_ids = resolve_bodies($status);
  is(scalar @body_ids, 2, 'both bodies resolved');
  is_deeply($body_coords{1}, [10, -20], 'colony coordinates captured');

  my @mcs = locate_mission_commands(\@body_ids);
  is(scalar @mcs, 2, 'a Mission Command per body');
  is($trade_for{1}, 101, 'trade ministry noted');

  %run_tally = ();
  %line_emitted = ();
  %vended_objectives = ();
  %completed_on = ();

  my $needed = needed_set_from_records();
  my $prioritized = prioritized_objectives({});
  my ($vended, $fresh) = churn_missions(\@mcs, $needed, $prioritized, {}, ['A' .. 'I']);
  is(scalar keys %$vended, 1, 'only the worthwhile mission survives churn');
  ok(-f File::Spec->catfile($dir, 'Tyleon_Water_Glyph', '7.json'), 'lcot record written');
  ok(-f File::Spec->catfile($dir, 'Toll_Booth', '8.json'), 'junk record written');
  is(scalar $client->calls_for('mission_skip'), 1, 'the junk mission is skipped to free its slot');
  my ($skip_call) = $client->calls_for('mission_skip');
  is_deeply([$skip_call->[1], $skip_call->[2]], [100, 8], 'skip via first vending building');
  my $junk_rec = read_json_file(File::Spec->catfile($dir, 'Toll_Booth', '8.json'));
  is($junk_rec->{status}, 'skipped', 'junk record marked skipped');
  is($junk_rec->{classification}, 'useless', 'junk classification stamped before the skip');
  retire_from_lists($vended, $fresh);

  my @work = classify_vended($vended, $needed, ['A' .. 'I'], {});
  my ($lcot_entry) = grep { $_->{rec}{id} == 7 } @work;
  is(scalar @work, 1, 'the junk mission is out of the work set');
  is($lcot_entry->{class}, 'lcot', 'lcot mission classified');
  is($lcot_entry->{rec}{lcot_letter}, 'G', 'lcot letter recorded');

  my %plan_lists = (1 => { plans => [] }, 2 => { plans => [] });
  fulfill_missions([$lcot_entry], \%plan_lists);
  is(scalar $client->calls_for('send_ship'), 1, 'probe sent to the objective target');
  my ($send_call) = $client->calls_for('send_ship');
  is_deeply($send_call->[2], { x => 10, y => -20 }, 'fleet movement sent by coordinates');
  is(scalar $client->calls_for('mission_complete'), 0, 'no completion attempt with ETA pending');

  my $rec_path = File::Spec->catfile($dir, 'Tyleon_Water_Glyph', '7.json');
  my $rec = read_json_file($rec_path);
  $rec->{actions}[0]{eta} = time() - 100;
  write_json_file($rec_path, $rec);
  my $fresh_entry = {
    mission => $lcot_mission,
    rec     => read_json_file($rec_path),
    on      => $lcot_entry->{on},
    class   => 'lcot',
  };

  fulfill_missions([$fresh_entry], \%plan_lists);
  is(scalar $client->calls_for('mission_complete'), 1, 'completion attempted once the ETA passed');
  is(scalar $client->calls_for('send_ship'), 1, 'no duplicate send after arrival recorded');
  $rec = read_json_file($rec_path);
  is($rec->{status}, 'completed', 'record marked completed');

  $missions_dir = $saved_dir;
  $server_mission_dir = $saved_missions;
  $noaction     = $saved_noaction;
  $quiet        = $saved_quiet;
};

subtest 'plan class keys normalize across formats' => sub {
  plan tests => 5;
  is(plan_class_key('Halls of Vrbansk'), 'hallsofvrbansk', 'display name');
  is(plan_class_key('Lacuna::DB::Result::Building::Permanent::HallsOfVrbansk'),
     'hallsofvrbansk', 'full classname');
  is(plan_class_key('Interdimensional Rift'), 'interdimensionalrift', 'display name with irregular casing');
  is(plan_class_key('Lacuna::DB::Result::Building::Permanent::InterDimensionalRift'),
     'interdimensionalrift', 'classname matches the same key');
  ok(plan_meets_spec(
       { class_name => 'Halls of Vrbansk', level => 1, extra => 0 },
       { class_name => 'Lacuna::DB::Result::Building::Permanent::HallsOfVrbansk', level => 1, extra => 0 },
     ), 'display-name reward meets classname-file spec');
};

subtest 'needed set from mission files' => sub {
  plan tests => 9;
  my $dir = tempdir(CLEANUP => 1);
  my $saved = $server_mission_dir;
  $server_mission_dir = $dir;
  my $lcot_file = File::Spec->catfile($dir, 'fake-tyleon-food.mission');
  open(my $fh, '>', $lcot_file) or die $!;
  print {$fh} <<"END";
# config-file-type: JSON 1
{
   "name" : "Fake Tyleon Food",
   "max_university_level" : "10",
   "mission_objective" : {
      "happiness" : "10000",
      "essentia" : "10",
      "resources" : { "lapis" : 1500, "cheese" : "1500" },
      "glyphs" : [ { "type" : "anthracite", "quantity" : "1" } ],
      "ships" : [ { "type" : "dory", "quantity" : 3, "speed" : "0",
                    "stealth" : "0", "hold_size" : "0", "combat" : "0",
                    "berth_level" : "1", "name" : "" } ],
      "plans" : [ { "classname" : "Lacuna::DB::Result::Building::Permanent::HallsOfVrbansk",
                    "level" : "1", "extra_build_level" : "0", "quantity" : 2 } ]
   },
   "mission_reward" : {
      "plans" : [ { "classname" : "Lacuna::DB::Result::Building::LCOTi",
                    "extra_build_level" : "0", "level" : "1", "quantity" : 1 } ]
   }
}
END
  close $fh;
  open($fh, '>', File::Spec->catfile($dir, 'fake-other.mission')) or die $!;
  print {$fh} "{\"name\":\"Other\",\"mission_objective\":{\"resources\":{\"gold\":9999}},\"mission_reward\":{\"resources\":{\"gold\":10}}}";
  close $fh;
  open($fh, '>', File::Spec->catfile($dir, 'fake-tyleon.part2')) or die $!;
  print {$fh} "{\"name\":\"Fake Part\",\"mission_objective\":{\"resources\":{\"wheat\":40000}},\"mission_reward\":{\"plans\":[{\"classname\":\"Lacuna::DB::Result::Building::LCOTd\",\"level\":\"1\",\"extra_build_level\":\"0\",\"quantity\":1}]}}";
  close $fh;

  my @parsed = lcot_objectives_from_files();
  is(scalar @parsed, 2, 'only LCOT-rewarding files contribute (mission and partN)');
  my $needed = union_needed(@parsed);
  is($needed->{resources}{lapis},   1500, 'resource quantities numified from strings');
  is($needed->{resources}{cheese}, 1500, 'resources merged');
  is($needed->{resources}{gold},  undef, 'non-LCOT file objectives excluded');
  is($needed->{resources}{wheat}, 40000, 'partN files included');
  is($needed->{glyphs}{anthracite}, 1, 'glyphs merged');
  is_deeply($needed->{ships}[0], {
    type => 'dory', quantity => 3, speed => 0, stealth => 0,
    hold_size => 0, combat => 0, berth_level => 1,
  }, 'ship specs normalized');

  my ($class) = classify_rewards(parse_items(['500 lapis']), $needed);
  is($class, 'useful', 'food rewards match the file-seeded needed set');

  ($class) = classify_rewards(
    parse_items(['1 Halls of Vrbansk level 1 plan']), $needed);
  is($class, 'useful', 'display-name plan reward matches a classname-file spec');

  $server_mission_dir = $saved;
};

subtest 'real clone seeds the needed set' => sub {
  plan tests => 3;
  skip 'no local lacuna_server clone', 3 unless -d $server_mission_dir;
  my @parsed = lcot_objectives_from_files();
  ok(scalar @parsed >= 25, 'at least 25 known LCOT missions parsed (' . scalar @parsed . ')');
  my $needed = union_needed(@parsed);
  ok($needed->{resources}{lapis},   'LCOT food objectives include lapis');
  ok($needed->{essentia} >= 100, 'LCOT essentia objective raises the floor to at least 110');
};

sub fake_server_lib {
  my $lib = shift;
  my $result_dir = File::Spec->catfile($lib, 'Lacuna', 'DB', 'Result');
  make_path($result_dir, File::Spec->catfile($result_dir, 'Building', 'Permanent'));
  open(my $fh, '>', File::Spec->catfile($result_dir, 'Plan.pm')) or die $!;
  print {$fh} <<"END";
package Lacuna::DB::Result::Plan;
my \$recipes = {
    'Lacuna::DB::Result::Building::Permanent::Grove'              => [qw(methane)],
    'Lacuna::DB::Result::Building::Permanent::HallsOfVrbansk A'  => [qw(goethite halite gypsum trona)],
#    'Lacuna::DB::Result::Building::Permanent::CommentedOut'      => [qw(bauxite)],
    'Lacuna::DB::Result::Building::Permanent::Sand'               => [qw(bauxite)],
};
END
  close $fh;
  open($fh, '>', File::Spec->catfile($result_dir, 'Building', 'Permanent', 'FakeMeadow.pm')) or die $!;
  print {$fh} "with 'Lacuna::Role::Building::UpgradeWithHalls';\n";
  close $fh;
  open($fh, '>', File::Spec->catfile($result_dir, 'Building', 'Permanent', 'FakeOther.pm')) or die $!;
  print {$fh} "use Moose;\n";
  close $fh;
  return $lib;
}

subtest 'glyph and halls plan keys' => sub {
  plan tests => 8;
  my $saved_lib   = $server_lib_dir;
  my $saved_cache = \%glyph_halls_cache;
  $server_lib_dir = fake_server_lib(tempdir(CLEANUP => 1));
  %glyph_halls_cache = ();

  my %keys = glyph_halls_plan_keys();
  ok($keys{grove},            'glyph recipe classes are included');
  ok($keys{hallsofvrbansk},   'HallsOfVrbansk recipe variants normalize to one key');
  ok($keys{fakemeadow},       'UpgradeWithHalls consumers are included');
  ok($keys{fakeother} // 0 == 0, 'plain buildings are not included');
  is($keys{commentedout}, undef, 'commented-out recipes are skipped');

  my $hit = rewards_glyph_halls(parse_items(['1 Grove level 1 plan']));
  is($hit, 'Grove', 'display-name reward matched by normalized key');

  $hit = rewards_glyph_halls(parse_items(['1 Halls of Vrbansk level 1 plan']));
  is($hit, 'Halls of Vrbansk', 'Halls plans themselves qualify');

  $hit = rewards_glyph_halls(parse_items(['1 Lapis Pie Bakery level 1+4 plan']));
  is($hit, undef, 'unknown plan classes do not qualify');

  %glyph_halls_cache = %$saved_cache;
  $server_lib_dir = $saved_lib;
};

subtest 'classification priorities' => sub {
  plan tests => 9;
  my $saved_dir     = $missions_dir;
  my $saved_lib     = $server_lib_dir;
  my $saved_missions = $server_mission_dir;
  my $saved_cache   = \%glyph_halls_cache;
  $missions_dir = tempdir(CLEANUP => 1);
  $server_lib_dir = fake_server_lib(tempdir(CLEANUP => 1));
  $server_mission_dir = tempdir(CLEANUP => 1);
  %glyph_halls_cache = ();

  my %vended = (
    1 => { mission => { id => 1, name => 'LCOT One',
                        objectives => [], rewards => ['1 Lost City of Tyleon (A) level 1 plan'] },
           rec => { id => 1, name => 'LCOT One', status => 'active',
                    actions => [], seen_on => {} },
           on => [{ body_id => 10, building_id => 100 }] },
    2 => { mission => { id => 2, name => 'Glyph Two',
                        objectives => [], rewards => ['1 Grove level 1 plan'] },
           rec => { id => 2, name => 'Glyph Two', status => 'active',
                    actions => [], seen_on => {} },
           on => [{ body_id => 10, building_id => 100 }] },
    3 => { mission => { id => 3, name => 'Plain Three',
                        objectives => [], rewards => ['5,000 gold'] },
           rec => { id => 3, name => 'Plain Three', status => 'active',
                    actions => [], seen_on => {} },
           on => [{ body_id => 10, building_id => 100 }] },
    4 => { mission => { id => 4, name => 'Junk Four',
                        objectives => ['5,000 gold'], rewards => [] },
           rec => { id => 4, name => 'Junk Four', status => 'active',
                    actions => [], seen_on => {} },
           on => [{ body_id => 10, building_id => 100 }] },
  );
  for my $id (keys %vended) {
    $vended{$id}{rec} = record_instance($missions_dir, $vended{$id}{mission}, 10, 100);
  }
  my $needed = union_needed(parse_items(['10,000 gold']));
  my @work = classify_vended(\%vended, $needed, ['A' .. 'I'], {});
  my ($lcot)  = grep { $_->{rec}{id} == 1 } @work;
  my ($glyph) = grep { $_->{rec}{id} == 2 } @work;
  my ($plain) = grep { $_->{rec}{id} == 3 } @work;
  my ($junk)  = grep { $_->{rec}{id} == 4 } @work;

  is($lcot->{rec}{priority}, 0, 'outstanding LCOT is top priority');
  is($lcot->{class}, 'lcot', 'LCOT class');
  is($glyph->{rec}{priority}, 2, 'glyph/halls plan rewards sit one step below LCOT');
  is($glyph->{class}, 'useful', 'glyph/halls mission is kept as useful');
  like($glyph->{rec}{classification_reason}, qr/^glyph\/halls plan Grove/, 'reason names the plan');
  is($plain->{rec}{priority}, 3, 'plain useful missions come last');
  is($plain->{class}, 'useful', 'plain useful class');
  is($junk->{class}, 'useless', 'junk stays useless');
  is($junk->{rec}{priority}, 9, 'useless missions are never prioritized');

  $missions_dir = $saved_dir;
  $server_lib_dir = $saved_lib;
  $server_mission_dir = $saved_missions;
  %glyph_halls_cache = %$saved_cache;
};

subtest 'refresh_classifications' => sub {
  plan tests => 8;
  my $saved_dir = $missions_dir;
  $missions_dir = tempdir(CLEANUP => 1);

  my $ore = { id => 51, name => 'Buried in Ore', objectives => ['30,000 water'],
              rewards => ['45,000 magnetite'], max_university_level => 20,
              description => 'x', date_posted => 'y' };
  my $ore_rec = record_instance($missions_dir, $ore, 1, 10);
  $ore_rec->{classification} = 'useless';
  $ore_rec->{priority} = 9;
  $ore_rec->{classification_reason} = 'nothing in the needed set';
  write_json_file(record_path($missions_dir, $ore_rec), $ore_rec);

  my $lcot = { id => 52, name => 'Old Tyleon Thing', objectives => [],
               rewards => ['1 Lost City of Tyleon (F) level 1 plan'], max_university_level => 20,
               description => 'x', date_posted => 'y' };
  my $lcot_rec = record_instance($missions_dir, $lcot, 1, 10);
  $lcot_rec->{classification} = 'useless';
  $lcot_rec->{priority} = 9;
  write_json_file(record_path($missions_dir, $lcot_rec), $lcot_rec);

  my $needed = union_needed(parse_items(['5,000 magnetite']));
  my $changed = refresh_classifications($needed, ['A' .. 'I'], {});
  is($changed, 2, 'both stale records reclassified');

  $ore_rec = read_json_file(record_path($missions_dir, $ore_rec));
  is($ore_rec->{classification}, 'useful', 'ore mission now useful against the seeded needed set');
  is($ore_rec->{priority}, 3, 'ore mission at plain-useful priority');
  is($ore_rec->{classification_reason}, 'resource magnetite', 'reason names the match');

  $lcot_rec = read_json_file(record_path($missions_dir, $lcot_rec));
  is($lcot_rec->{classification}, 'lcot', 'retired LCOT record reclassified as lcot');
  is($lcot_rec->{priority}, 0, 'outstanding letter priority');
  is($lcot_rec->{lcot_letter}, 'F', 'letter recorded');

  $changed = refresh_classifications($needed, ['A' .. 'I'], {});
  is($changed, 0, 'second pass is a no-op');

  $missions_dir = $saved_dir;
};

sub fake_constants_lib {
  my $lib = shift;
  make_path(File::Spec->catfile($lib, 'Lacuna'));
  open(my $fh, '>', File::Spec->catfile($lib, 'Lacuna', 'Constants.pm')) or die $!;
  print {$fh} "use constant FOOD_TYPES => (qw(cheese algae));\n";
  print {$fh} "use constant ORE_TYPES => (qw(magnetite gold));\n";
  close $fh;
  return $lib;
}

subtest 'resource categories and the trade rule' => sub {
  plan tests => 10;
  my $saved_lib = $server_lib_dir;
  my (@saved_ore, @saved_food);
  $server_lib_dir = fake_constants_lib(tempdir(CLEANUP => 1));
  @saved_ore  = @ore_types;
  @saved_food = @food_types;
  @ore_types  = ();
  @food_types = ();

  is(resource_category('magnetite'), 'ore',  'ore type categorized');
  is(resource_category('cheese'),    'food', 'food type categorized');
  is(resource_category('water'),     'water', 'water categorized');
  is(resource_category('unobtanium'), undef, 'unknown resource uncategorized');

  my %context = (
    prioritized_consumed => { water => 1, cheese => 1 },
    rates => { water => 500, ore => 2000, food => 5000, energy => 0, waste => 0 },
  );

  ok(trade_useless(parse_items(['45,000 magnetite']), parse_items(['30,000 water']), \%context),
     'water-for-ore trade is bad when ore outproduces water');
  ok(!trade_useless(parse_items(['45,000 magnetite']), parse_items(['30,000 water']),
      { %context, rates => { water => 5000, ore => 200, food => 500, energy => 0, waste => 0 } }),
     'same trade is fine when water is the faster category');
  ok(!trade_useless(parse_items(['45,000 magnetite']), parse_items(['30,000 gold']), \%context),
     'unprioritized consumed resource leaves the rule inert');
  ok(!trade_useless(
      parse_items(['45,000 magnetite', '    1 Dory (speed: 1, stealth: 0, hold size: 0, combat: 0, berth: 1)']),
      parse_items(['30,000 water']), \%context),
     'ship rewards make it not a pure trade');
  ok(!trade_useless(parse_items(['5,000 algae']), parse_items(['5,000 cheese']), \%context),
     'same-category trades are never slower');
  ok(trade_useless(parse_items(['5,000 cheese']), parse_items(['30,000 water']), \%context),
     'water-for-food trade is bad when food outproduces water');

  @ore_types  = @saved_ore;
  @food_types = @saved_food;
  $server_lib_dir = $saved_lib;
};

subtest 'prioritized consumed resources' => sub {
  plan tests => 4;
  my $saved_missions = $server_mission_dir;
  my $saved_lib      = $server_lib_dir;
  my $saved_cache    = \%glyph_halls_cache;
  $server_mission_dir = tempdir(CLEANUP => 1);
  $server_lib_dir = fake_server_lib(tempdir(CLEANUP => 1));
  %glyph_halls_cache = ();

  open(my $fh, '>', File::Spec->catfile($server_mission_dir, 'lcot-water.mission')) or die $!;
  print {$fh} '{"name":"LCOT Water","mission_objective":{"resources":{"water":25000}},'
            . '"mission_reward":{"plans":[{"classname":"Lacuna::DB::Result::Building::LCOTd","level":"1","extra_build_level":"0","quantity":1}]}}';
  close $fh;
  open($fh, '>', File::Spec->catfile($server_mission_dir, 'grove-cheese.mission')) or die $!;
  print {$fh} '{"name":"Grove Cheese","mission_objective":{"resources":{"cheese":40000}},'
            . '"mission_reward":{"plans":[{"classname":"Lacuna::DB::Result::Building::Permanent::Grove","level":"1","extra_build_level":"0","quantity":1}]}}';
  close $fh;
  open($fh, '>', File::Spec->catfile($server_mission_dir, 'plain-gold.mission')) or die $!;
  print {$fh} '{"name":"Plain Gold","mission_objective":{"resources":{"gold":10000}},'
            . '"mission_reward":{"resources":{"cheese":10}}}';
  close $fh;

  my $consumed = prioritized_consumed_resources({});
  ok($consumed->{water},  'LCOT mission resources are prioritized consumption');
  ok($consumed->{cheese}, 'glyph/halls mission resources are prioritized consumption');
  ok(!$consumed->{gold},   'plain missions do not mark their resources');

  my %vended = (
    9 => { mission => { id => 9, name => 'Live LCOT',
                       objectives => ['1,000 lapis'],
                       rewards => ['1 Lost City of Tyleon (B) level 1 plan'] } },
  );
  $consumed = prioritized_consumed_resources(\%vended);
  ok($consumed->{lapis}, 'vended LCOT instances add their consumed resources');

  $server_mission_dir = $saved_missions;
  $server_lib_dir = $saved_lib;
  %glyph_halls_cache = %$saved_cache;
};

subtest 'bad trade classifies useless and skips' => sub {
  plan tests => 8;
  my $saved_dir      = $missions_dir;
  my $saved_missions = $server_mission_dir;
  my $saved_lib      = $server_lib_dir;
  my (@saved_ore, @saved_food);
  @saved_ore  = @ore_types;
  @saved_food = @food_types;
  $missions_dir = tempdir(CLEANUP => 1);
  $server_mission_dir = tempdir(CLEANUP => 1);
  $server_lib_dir = fake_constants_lib(fake_server_lib(tempdir(CLEANUP => 1)));
  @ore_types = ();
  @food_types = ();
  %glyph_halls_cache = ();

  my %vended = (
    7 => { mission => { id => 7, name => 'Buried in Ore',
                        objectives => ['30,000 water'],
                        rewards => ['45,000 magnetite'],
                        max_university_level => 20, description => 'x', date_posted => 'y' },
           rec => undef, on => [{ body_id => 10, building_id => 100 }] },
  );
  $vended{7}{rec} = record_instance($missions_dir, $vended{7}{mission}, 10, 100);
  my $needed = union_needed(parse_items(['5,000 magnetite']));
  my $context = {
    prioritized_consumed => { water => 1 },
    rates => { water => 500, ore => 2000, food => 5000, energy => 0, waste => 0 },
  };
  my @work = classify_vended(\%vended, $needed, ['A' .. 'I'], $context);
  my ($entry) = @work;
  is($entry->{class}, 'useless', 'needed-reward trade still useless when it drains a scarcer needed resource');
  is($entry->{rec}{priority}, 9, 'bad trade never prioritized');
  like($entry->{rec}{classification_reason}, qr/^bad trade: consumes needed water/,
       'reason names the trade imbalance');

  ok(should_skip('useless', parse_items(['45,000 magnetite']), parse_items(['30,000 water']), $context),
     'bad trades are skippable');
  ok(!should_skip('useless', parse_items(['45,000 magnetite']), parse_items(['30,000 water']),
      { %$context, rates => { water => 5000, ore => 200, food => 500, energy => 0, waste => 0 } }),
     'good trades are not skipped');

  my $rec_path = record_path($missions_dir, { name => 'Buried in Ore', id => 7 });
  my $stale = read_json_file($rec_path);
  $stale->{classification} = 'useful';
  $stale->{priority} = 3;
  $stale->{classification_reason} = 'resource magnetite';
  write_json_file($rec_path, $stale);

  my $changed = refresh_classifications($needed, ['A' .. 'I'], $context);
  is($changed, 1, 'record refresh also applies the trade rule');
  my $rec = read_json_file($rec_path);
  is($rec->{classification}, 'useless', 'refreshed record is useless');
  is($rec->{classification_reason}, $entry->{rec}{classification_reason},
     'refreshed record carries the bad-trade reason');

  $missions_dir = $saved_dir;
  $server_mission_dir = $saved_missions;
  $server_lib_dir = $saved_lib;
  @ore_types  = @saved_ore;
  @food_types = @saved_food;
};

subtest 'accumulation time' => sub {
  plan tests => 6;
  my $rates = { water => 500, ore => 2000, food => 5000, energy => 1000, waste => 500 };
  is(accumulation_time({ gold => 10000 }, $rates), 5, 'ore accumulation in hours');
  is(accumulation_time({ cheese => 5000, gold => 2000 }, $rates), 2, 'categories sum');
  is(accumulation_time({ food => 350, ore => 5500, water => 700 }, $rates),
     350/5000 + 2.75 + 1.4, 'cost-hash category keys accepted');
  is(accumulation_time({ unobtanium => 1000 }, $rates, 'skip'), 0, 'unknown resource skipped');
  is(accumulation_time({ gold => 1000 }, { %$rates, ore => 0 }, 'inf'), 9e9,
     'zero-rate category is infinite on the pay side');
  is(accumulation_time({ gold => 1000 }, { %$rates, ore => 0 }, 'skip'), 0,
     'zero-rate category skipped on the get side');
};

subtest 'ship trade rule' => sub {
  plan tests => 12;
  my (@saved_ore, @saved_food);
  @saved_ore  = @ore_types;
  @saved_food = @food_types;
  @ore_types  = ();
  @food_types = ();
  my $rates = { water => 500, ore => 2000, food => 5000, energy => 1000, waste => 500 };
  my $dory_build = 350/5000 + 700/500 + 3250/1000 + 5500/2000 + 400/500;
  my $yards = {
    dory => { buildable => 2,
              attributes => { speed => 1250, stealth => 4100, hold_size => 400,
                              combat => 0, berth_level => 1 },
              build_time => $dory_build },
  };
  my $specs = {
    dory => [ { type => 'dory', quantity => 1, speed => 0, stealth => 0,
                hold_size => 2000, combat => 0, berth_level => 1 } ],
  };
  my %context = ( prioritized_ship_specs => $specs, rates => $rates, yard_buildable => $yards );

  my $rock_out_rewards = parse_items([
    '    1 Dory (speed: 3,500, stealth: 2,150, hold size: 5,000, combat: 0, berth: 1)']);
  my $rock_out_objectives = parse_items([
    '10,000 bauxite', '5,000 gold', '10,000 goethite', '5,000 chromite']);
  ok(!ship_trade_useless($rock_out_rewards, $rock_out_objectives, \%context),
     'ROCK OUT kept: 5000-hold dory is unique against 400-hold yards');

  my $generous_yards = {
    dory => { buildable => 2,
              attributes => { speed => 3900, stealth => 4400, hold_size => 3000,
                              combat => 0, berth_level => 1 },
              build_time => $dory_build },
  };
  my %beatable = (%context, yard_buildable => $generous_yards);
  like(ship_trade_useless($rock_out_rewards, $rock_out_objectives, \%beatable),
       qr/^pays 15\.0h/,
       'same trade useless when yards already build better dories');

  ok(!ship_trade_useless($rock_out_rewards, parse_items(['100 gold']), \%beatable),
     'cheap missions are fine even without unique stats');

  my $snark_rewards = parse_items([
    '    1 Snark (speed: 3,500, stealth: 2,150, hold size: 0, combat: 0, berth: 1)']);
  ok(!ship_trade_useless($snark_rewards, $rock_out_objectives, \%beatable),
     'unbuildable ship types keep their exchange value');

  my $mixed_rewards = parse_items([
    '    1 Dory (speed: 3,500, stealth: 2,150, hold size: 5,000, combat: 0, berth: 1)',
    '10,000 cheese']);
  ok(!ship_trade_useless($mixed_rewards, parse_items(['20,000 bauxite']), \%beatable),
     'reward resources are credited on the get side');

  ok(ship_trade_useless($rock_out_rewards, $rock_out_objectives, \%beatable),
     'no credit without resource rewards');

  my $plan_rewards = parse_items([
    '    1 Dory (speed: 3,500, stealth: 2,150, hold size: 5,000, combat: 0, berth: 1)',
    '1 Halls of Vrbansk level 1 plan']);
  ok(!ship_trade_useless($plan_rewards, $rock_out_objectives, \%beatable),
     'plan rewards make the rule inert');

  ok(ship_trade_useless($rock_out_rewards, $rock_out_objectives,
      { %beatable, prioritized_ship_specs => {} }),
     'no prioritized specs means no rescue, only the cost comparison');

  my ($class, $priority, $reason)
    = classification_for($rock_out_rewards, $rock_out_objectives, union_needed(), {}, \%beatable);
  is($class, 'useless', 'bad ship trade classifies useless');
  is($priority, 9, 'bad ship trade never prioritized');
  like($reason, qr/^bad trade: pays 15\.0h/, 'reason carries the accounting');

  ok(should_skip('useless', $rock_out_rewards, $rock_out_objectives, \%beatable),
     'bad ship trades are skippable');

  @ore_types  = @saved_ore;
  @food_types = @saved_food;
};

subtest 'yard buildable data' => sub {
  plan tests => 7;
  my $rates = { water => 500, ore => 2000, food => 5000, energy => 1000, waste => 500 };
  my $saved_client = $client;
  $client = FakeClient->new(
    buildings => {},
    responses => {
      yard_buildable => sub {
        my ($self, $yard_id) = @_;
        return { buildable => {
          $yard_id == 1
          ? (dory => { can => 1,
                       attributes => { speed => 1250, stealth => 4100, hold_size => 400,
                                       combat => 0, berth_level => 1 },
                       cost => { food => 350, water => 700, energy => 3250, ore => 5500, waste => 400 } })
          : (dory => { can => 0,
                       attributes => { speed => 1462, stealth => 4674, hold_size => 15120,
                                       combat => 0, berth_level => 1 },
                       cost => { food => 356, water => 711, energy => 3302, ore => 5588, waste => 508 } },
             scow => { can => 1,
                       attributes => { speed => 100, stealth => 0, hold_size => 1000,
                                       combat => 0, berth_level => 1 },
                       cost => { food => 310, water => 580, energy => 1600, ore => 5200, waste => 400 } }),
        } };
      },
    },
  );
  my $data = yard_buildable_data([1, 2], $rates);
  is($data->{dory}{buildable}, 2, 'every yard listing the type counts as buildable');
  is($data->{dory}{can_now}, 1, 'can_now tracks the yards that could start immediately');
  is($data->{dory}{attributes}{hold_size}, 15120,
     'attributes take the max across listing yards');
  ok(abs($data->{dory}{build_time} - (350/5000 + 700/500 + 3250/1000 + 5500/2000 + 400/500)) < 1e-9,
     'build time is the cheapest accumulated cost across yards');
  is($data->{scow}{buildable}, 1, 'second yard contributes its own types');
  is($data->{scow}{can_now}, 1, 'scow yard could start now');
  my $can0_only = yard_buildable_data([2], $rates);
  ok($can0_only->{dory}{buildable} == 1 && $can0_only->{dory}{can_now} == 0,
     'a fully dock-blocked yard still reports the type as buildable');
  $client = $saved_client;
};

subtest 'prioritized ship specs' => sub {
  plan tests => 4;
  my $saved_missions = $server_mission_dir;
  my $saved_lib      = $server_lib_dir;
  my $saved_cache    = \%glyph_halls_cache;
  $server_mission_dir = tempdir(CLEANUP => 1);
  $server_lib_dir = fake_server_lib(tempdir(CLEANUP => 1));
  %glyph_halls_cache = ();

  open(my $fh, '>', File::Spec->catfile($server_mission_dir, 'jazz.mission')) or die $!;
  print {$fh} '{"name":"Jazz","mission_objective":{"ships":[{"type":"dory","quantity":1,"hold_size":2000,'
            . '"speed":"100","stealth":"0","combat":"0","berth_level":"1"}]},'
            . '"mission_reward":{"plans":[{"classname":"Lacuna::DB::Result::Building::LCOTg","level":"1","extra_build_level":"0","quantity":1}]}}';
  close $fh;
  open($fh, '>', File::Spec->catfile($server_mission_dir, 'scowy.mission')) or die $!;
  print {$fh} '{"name":"Scowy","mission_objective":{"ships":[{"type":"scow","quantity":2,"hold_size":150000,'
            . '"speed":"1","stealth":"0","combat":"0","berth_level":"1"}]},'
            . '"mission_reward":{"plans":[{"classname":"Lacuna::DB::Result::Building::Permanent::Grove","level":"1","extra_build_level":"0","quantity":1}]}}';
  close $fh;

  my $specs = prioritized_ship_specs({});
  is($specs->{dory}[0]{hold_size}, 2000, 'LCOT mission ship specs collected');
  is($specs->{scow}[0]{hold_size}, 150000, 'glyph/halls mission ship specs collected');
  is($specs->{dory}[0]{speed}, 100, 'string stats numified');
  is(scalar keys %$specs, 2, 'types keyed');

  $server_mission_dir = $saved_missions;
  $server_lib_dir = $saved_lib;
  %glyph_halls_cache = %$saved_cache;
};

subtest 'body label' => sub {
  plan tests => 4;
  %body_name = (785996 => 'Noseeum', 577083 => 'Confidence');
  is(body_label(785996), 'Noseeum', 'known body labeled by name');
  is(body_label(999), 999, 'unknown id passes through');
  is(body_label('untracked'), 'untracked', 'non-numeric passes through');
  is(body_label(undef), '', 'undef safe');
  %body_name = ();
};

subtest 'trade ship selection and source gate' => sub {
  plan tests => 4;
  %ships_by_body = (
    10 => [
      { id => 1, type => 'dory',    task => 'Docked',     hold_size => 5000 },
      { id => 2, type => 'barge',   task => 'Travelling', hold_size => 20000 },
      { id => 3, type => 'probe',   task => 'Docked',     hold_size => 100 },
      { id => 4, type => 'galleon', task => 'Docked',     hold_size => 100000 },
    ],
  );
  my $ship = trade_ship_for(10, { dory => 1, barge => 1, galleon => 1 });
  is($ship->{id}, 4, 'biggest docked trade-capable hold wins');
  $ship = trade_ship_for(10, { dory => 1 });
  is($ship->{id}, 1, 'type filter narrows the choice');
  is(trade_ship_for(10, {}), undef, 'no capable types means no hauler');
  is(trade_ship_for(11, { dory => 1 }), undef, 'unknown body has no hauler');
  %ships_by_body = ();
};

subtest 'anchor stored via client cache' => sub {
  plan tests => 3;
  my $saved_client = $client;
  $client = FakeClient->new(responses => {
    trade_stored_resources => { resources => { gold => 5 } },
  });
  is_deeply(anchor_stored(42), { gold => 5 }, 'stored resources served from the client cache');
  $client = FakeClient->new(responses => {});
  is_deeply(anchor_stored(43), {}, 'missing entry degrades to empty');
  $client = FakeClient->new(responses => {
    trade_stored_resources => { resources => undef },
  });
  is_deeply(anchor_stored(44), {}, 'resources-less entry degrades to empty');
  $client = $saved_client;
};

subtest 'record-only missions on excluded anchors' => sub {
  plan tests => 4;
  my $saved_noaction = $noaction;
  $noaction = 0;
  my $saved = { dir => $missions_dir, excluded => { %excluded },
                ships => { %ships_by_body }, trade => { %trade_for },
                ports => { %ports_for }, client => $client, specs => $prioritized_specs,
                names => { %body_name } };
  $missions_dir = tempdir(CLEANUP => 1);
  $prioritized_specs = {};
  %trade_for = (10 => 502, 30 => 503);
  %ports_for = (10 => [10], 30 => [10]);
  %body_name = (30 => 'Noseeum');
  %excluded = (30 => 1);
  %ships_by_body = (10 => [], 30 => []);

  my $mission = {
    id => 8, name => 'Gold Digger', description => 'x',
    objectives => ['5,000 gold'],
    rewards => ['1 Lost City of Tyleon (A) level 1 plan'],
    max_university_level => 20, date_posted => 'y',
  };
  my $entry = {
    rec => record_instance($missions_dir, $mission, 30, 300),
    mission => $mission,
    on => [ { body_id => 30, building_id => 300 } ],
    class => 'useful',
  };
  $client = FakeClient->new(responses => {
    trade_stored_resources => { resources => { gold => 20000 } },
  });

  fulfill_missions([$entry], { 10 => { plans => [] }, 30 => { plans => [] } });
  is(scalar $client->calls_for('trade_stored_resources'), 0,
     'no stored reads for a record-only anchor');
  is(scalar $client->calls_for('empire_status'), 0,
     'no empire status reads for a record-only anchor');
  my ($blocker) = grep { $_->{action} eq 'blocker' } @{$entry->{rec}{actions}};
  ok($blocker, 'exclusion blocker recorded');
  like($blocker->{note}, qr/anchor excluded/, 'blocker names the reason');

  %body_name = ();
  %excluded = %{$saved->{excluded}};
  ($client, $prioritized_specs) = ($saved->{client}, $saved->{specs});
  %ships_by_body = %{$saved->{ships}};
  %trade_for = %{$saved->{trade}};
  %ports_for = %{$saved->{ports}};
  $missions_dir = $saved->{dir};
  $noaction = $saved_noaction;
};

sub capture_stdout {
  my $code = shift;
  my $out = '';
  open(my $saved, '>&', STDOUT) or die "Can't dup STDOUT: $!";
  close STDOUT;
  open(STDOUT, '>', \$out) or die "Can't redirect STDOUT: $!";
  $code->();
  close STDOUT;
  open(STDOUT, '>&', $saved) or die "Can't restore STDOUT: $!";
  close $saved;
  return $out;
}

sub transmute_state_client {
  my (%responses) = @_;
  return FakeClient->new(responses => {
    empire_status => { essentia => 100 },
    body_status => { happiness => 50000 },
    glyph_list => { glyphs => [] },
    trade_stored_resources => { resources => { gold => 100, bauxite => 20000 } },
    'transporter/trade_one_for_one' => { status => {} },
    %responses,
  });
}

sub transmute_entry {
  my (%args) = @_;
  my $mission = {
    id => 21, name => 'Gold Digger', description => 'x',
    objectives => $args{objectives} // ['5,000 gold'],
    rewards => ['1 Lost City of Tyleon (A) level 1 plan'],
    max_university_level => 20, date_posted => 'y',
  };
  return {
    rec => record_instance($missions_dir, $mission, 20, 200),
    mission => $mission,
    on => [ { body_id => 20, building_id => 200 } ],
    class => 'lcot',
  };
}

sub save_transmute_state {
  return {
    client => $client, dir => $missions_dir, noaction => $noaction,
    cap => $transmute_cap, floor => $essentia_floor, sst => $sst_body_id,
    quiet => $quiet,
    transporter => { %transporter_for }, excluded => { %excluded },
    names => { %body_name }, ships => { %ships_by_body },
    trade => { %trade_for }, ports => { %ports_for },
  };
}

sub restore_transmute_state {
  my $saved = shift;
  ($client, $missions_dir, $noaction, $transmute_cap, $essentia_floor,
   $sst_body_id, $quiet) = @{$saved}{qw(client dir noaction cap floor sst quiet)};
  %transporter_for = %{$saved->{transporter}};
  %excluded = %{$saved->{excluded}};
  %body_name = %{$saved->{names}};
  %ships_by_body = %{$saved->{ships}};
  %trade_for = %{$saved->{trade}};
  %ports_for = %{$saved->{ports}};
  return;
}

subtest 'transmutation disabled by default' => sub {
  plan tests => 3;
  my $saved = save_transmute_state();
  $noaction = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  $sst_body_id = 20;
  %transporter_for = (20 => 999);
  %excluded = ();
  %body_name = (20 => 'Anchor');
  %ships_by_body = (20 => []);
  %trade_for = ();
  %ports_for = ();
  $transmute_cap = 0;
  $client = transmute_state_client();

  my $entry = transmute_entry();
  fulfill_missions([$entry], { 20 => { plans => [] } });
  is(scalar $client->calls_for('transporter/trade_one_for_one'), 0,
     'no swap when transmutation is disabled by default');
  my ($blocker) = grep { $_->{action} eq 'blocker' } @{$entry->{rec}{actions}};
  is($blocker->{note}, 'short 4900 gold', 'shortfall reported in one aggregated note');
  is(scalar $client->calls_for('mission_complete'), 0,
     'completion not attempted while short');
  restore_transmute_state($saved);
};

subtest 'transmutation covers a sole resource gap' => sub {
  plan tests => 5;
  my $saved = save_transmute_state();
  $noaction = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  $sst_body_id = 20;
  %transporter_for = (20 => 999);
  %excluded = ();
  %body_name = (20 => 'Anchor');
  %ships_by_body = (20 => []);
  %trade_for = ();
  %ports_for = ();
  $transmute_cap = 1;
  $client = transmute_state_client();

  my $entry = transmute_entry();
  fulfill_missions([$entry], { 20 => { plans => [] } });
  is(scalar $client->calls_for('transporter/trade_one_for_one'), 1,
     'one swap covers the sole gap');
  my ($swap) = $client->calls_for('transporter/trade_one_for_one');
  is_deeply([@$swap[1..4]], [999, 'bauxite', 'gold', 4900],
            'swap trades surplus bauxite for the shortfall');
  my ($transmuted) = grep { $_->{action} eq 'transmute' } @{$entry->{rec}{actions}};
  ok($transmuted && $transmuted->{result} eq 'ok', 'transmute action recorded');
  is(scalar(grep { $_->{action} eq 'blocker' } @{$entry->{rec}{actions}}), 0,
     'covered resource is not reported short');
  is(scalar $client->calls_for('mission_complete'), 0,
     'completion deferred to the next run');
  restore_transmute_state($saved);
};

subtest 'transmutation blocked by another hard shortfall' => sub {
  plan tests => 3;
  my $saved = save_transmute_state();
  $noaction = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  $sst_body_id = 20;
  %transporter_for = (20 => 999);
  %excluded = ();
  %body_name = (20 => 'Anchor');
  %ships_by_body = (20 => []);
  %trade_for = ();
  %ports_for = ();
  $transmute_cap = 1;
  $client = transmute_state_client();

  my $entry = transmute_entry(objectives => ['5,000 gold', '60,000 happiness.']);
  fulfill_missions([$entry], { 20 => { plans => [] } });
  is(scalar $client->calls_for('transporter/trade_one_for_one'), 0,
     'no swap when another shortfall dooms the mission');
  my ($blocker) = grep { $_->{action} eq 'blocker' } @{$entry->{rec}{actions}};
  is($blocker->{note}, 'short 10000 happiness, 4900 gold',
     'happiness and gold in one aggregated note');
  is(scalar(grep { $_->{action} eq 'blocker' } @{$entry->{rec}{actions}}), 1,
     'exactly one blocker action for the mission');
  restore_transmute_state($saved);
};

subtest 'shortfalls aggregate into a single line' => sub {
  plan tests => 4;
  my $saved = save_transmute_state();
  $noaction = 0;
  $quiet = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  $sst_body_id = 20;
  %transporter_for = (20 => 999);
  %excluded = ();
  %body_name = (20 => 'Anchor');
  %ships_by_body = (20 => []);
  %trade_for = ();
  %ports_for = ();
  $transmute_cap = 0;
  %run_tally = ();
  %line_emitted = ();
  $client = transmute_state_client();

  my $entry = transmute_entry(objectives => ['5,000 gold', '2,000 water',
                                             '2 anthracite glyph']);
  my $out = capture_stdout(sub {
    fulfill_missions([$entry], { 20 => { plans => [] } });
  });
  like($out, qr/missionary: Anchor: Gold Digger \(id 21\): -> blocked waiting on resources \(2 anthracite glyphs, 4900 gold, 2000 water\)/,
       'all shortfalls in the single mission line');
  is(scalar(() = $out =~ /missionary: Anchor: Gold Digger/g), 1,
     'exactly one line for the mission');
  is($run_tally{'blocked waiting on resources'}, 1, 'result tallied for the summary');
  my ($blocker) = grep { $_->{action} eq 'blocker' } @{$entry->{rec}{actions}};
  is($blocker->{note}, 'short 2 anthracite glyphs, 4900 gold, 2000 water',
     'one blocker note carries the whole list');
  restore_transmute_state($saved);
};

subtest 'fleet movements consume the docked snapshot' => sub {
  plan tests => 5;
  my $saved = save_transmute_state();
  my $saved_coords = { %body_coords };
  $noaction = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  %transporter_for = ();
  %trade_for = ();
  %ports_for = ();
  %excluded = ();
  %body_name = (10 => 'Alpha');
  %body_coords = (10 => [10, -20]);
  %ships_by_body = (10 => [
    { id => 11, name => 'Probe', type => 'probe', task => 'Docked',
      speed => 100, stealth => 0, hold_size => 0, combat => 0, berth_level => 1 },
    { id => 12, name => 'Probe', type => 'probe', task => 'Docked',
      speed => 100, stealth => 0, hold_size => 0, combat => 0, berth_level => 1 },
  ]);
  $client = FakeClient->new(responses => {
    empire_status => { essentia => 100 },
    body_status => { happiness => 1000 },
    trade_stored_resources => { resources => {} },
    send_ship => sub {
      my ($self, $ship_id, $target) = @_;
      return { ship => { id => $ship_id, date_arrives => future_stamp(time() + 7200) } };
    },
  });

  my $mission = {
    id => 31, name => 'Probe Pair', description => 'x',
    objectives => [ '1 Send Probe to Sol (10,-20).', '1 Send Probe to Luna (30,-40).' ],
    rewards => ['1 Lost City of Tyleon (A) level 1 plan'],
    max_university_level => 20, date_posted => 'y',
  };
  my $entry = {
    rec => record_instance($missions_dir, $mission, 10, 100),
    mission => $mission,
    on => [ { body_id => 10, building_id => 100 } ],
    class => 'lcot',
  };
  fulfill_missions([$entry], { 10 => { plans => [] } });

  my @sends = $client->calls_for('send_ship');
  is(scalar @sends, 2, 'one send per movement');
  is_deeply([ sort { $a <=> $b } map { $_->[1] } @sends ], [11, 12],
            'distinct docked ships consumed for the two movements');
  is(scalar(grep { ($_->{task} || '') eq 'Travelling' } @{$ships_by_body{10}}), 2,
     'sent ships leave the docked snapshot');
  is(scalar $client->calls_for('mission_complete'), 0,
     'completion deferred while movements are in flight');
  is(scalar(grep { $_->{action} eq 'blocker' } @{$entry->{rec}{actions}}), 0,
     'no blocker when every movement got a ship');

  restore_transmute_state($saved);
  %body_coords = %$saved_coords;
};

subtest 'fleet movement without a spare docked ship is a blocker' => sub {
  plan tests => 4;
  my $saved = save_transmute_state();
  my $saved_coords = { %body_coords };
  $noaction = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  %transporter_for = ();
  %trade_for = ();
  %ports_for = ();
  %excluded = ();
  %body_name = (10 => 'Alpha');
  %body_coords = (10 => [10, -20]);
  %ships_by_body = (10 => [
    { id => 11, name => 'Probe', type => 'probe', task => 'Docked',
      speed => 100, stealth => 0, hold_size => 0, combat => 0, berth_level => 1 },
  ]);
  $client = FakeClient->new(responses => {
    empire_status => { essentia => 100 },
    body_status => { happiness => 1000 },
    trade_stored_resources => { resources => {} },
    send_ship => sub {
      my ($self, $ship_id, $target) = @_;
      return { ship => { id => $ship_id, date_arrives => future_stamp(time() + 7200) } };
    },
  });

  my $mission = {
    id => 32, name => 'Probe Solo', description => 'x',
    objectives => [ '1 Send Probe to Sol (10,-20).', '1 Send Probe to Luna (30,-40).' ],
    rewards => ['1 Lost City of Tyleon (A) level 1 plan'],
    max_university_level => 20, date_posted => 'y',
  };
  my $entry = {
    rec => record_instance($missions_dir, $mission, 10, 100),
    mission => $mission,
    on => [ { body_id => 10, building_id => 100 } ],
    class => 'lcot',
  };
  fulfill_missions([$entry], { 10 => { plans => [] } });

  my @sends = $client->calls_for('send_ship');
  is(scalar @sends, 1, 'the only docked ship is sent once');
  is($sends[0][1], 11, 'the in-flight ship is not re-picked');
  my ($blocker) = grep { $_->{action} eq 'blocker'
                          && ($_->{note} // '') =~ /no probe for fleet movement/ }
                        @{$entry->{rec}{actions}};
  ok($blocker, 'the unmet movement is reported as a hard blocker');
  is(scalar $client->calls_for('mission_complete'), 0,
     'completion not attempted while a movement is unmet');

  restore_transmute_state($saved);
  %body_coords = %$saved_coords;
};

subtest 'fleet movements send from the nearest body with a docked ship' => sub {
  plan tests => 3;
  my $saved = save_transmute_state();
  my $saved_coords = { %body_coords };
  $noaction = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  reset_star_db();
  %transporter_for = ();
  %trade_for = ();
  %ports_for = ();
  %excluded = ();
  %yards_for = ();
  %body_name = (10 => 'Alpha', 20 => 'Beta');
  %body_coords = (10 => [0, 0], 20 => [100, 0]);
  %ships_by_body = (
    10 => [ { id => 11, name => 'Probe', type => 'probe', task => 'Docked',
             speed => 100, stealth => 0, hold_size => 0, combat => 0, berth_level => 1 } ],
    20 => [ { id => 21, name => 'Probe', type => 'probe', task => 'Docked',
             speed => 100, stealth => 0, hold_size => 0, combat => 0, berth_level => 1 } ],
  );
  my %sent;
  $client = FakeClient->new(responses => {
    empire_status => { essentia => 100 },
    body_status => { happiness => 1000 },
    trade_stored_resources => { resources => {} },
    send_ship => sub {
      my ($self, $ship_id, $target) = @_;
      $sent{$ship_id} = [$target->{x}, $target->{y}];
      return { ship => { id => $ship_id, date_arrives => future_stamp(time() + 7200) } };
    },
  });

  my $mission = {
    id => 33, name => 'Near Far', description => 'x',
    objectives => [ '1 Send Probe to East Star (90,5).', '1 Send Probe to West Star (5,5).' ],
    rewards => ['1 Lost City of Tyleon (A) level 1 plan'],
    max_university_level => 20, date_posted => 'y',
  };
  my $entry = {
    rec => record_instance($missions_dir, $mission, 10, 100),
    mission => $mission,
    on => [ { body_id => 10, building_id => 100 } ],
    class => 'lcot',
  };
  fulfill_missions([$entry], { 10 => { plans => [] }, 20 => { plans => [] } });

  is_deeply(\%sent, { 21 => [90, 5], 11 => [5, 5] },
            'each movement dispatched from the body nearest its target');
  is(scalar $client->calls_for('send_ship'), 2, 'both movements sent');
  is(scalar(grep { $_->{action} eq 'blocker' } @{$entry->{rec}{actions}}), 0,
     'no blockers when every movement got a ship');

  restore_transmute_state($saved);
  %body_coords = %$saved_coords;
};

subtest 'recently probed or scanned targets skip the send' => sub {
  plan tests => 7;
  my $saved = save_transmute_state();
  my $saved_coords = { %body_coords };
  $noaction = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  %transporter_for = ();
  %trade_for = ();
  %ports_for = ();
  %excluded = ();
  %yards_for = ();
  %body_name = (10 => 'Alpha');
  %body_coords = (10 => [0, 0]);
  %ships_by_body = (10 => [
    (map { { id => $_, name => 'Probe', type => 'probe', task => 'Docked',
             speed => 100, stealth => 0, hold_size => 0, combat => 0, berth_level => 1 } }
         11 .. 14 ),
    (map { { id => $_, name => 'Scanner', type => 'scanner', task => 'Docked',
             speed => 100, stealth => 0, hold_size => 0, combat => 0, berth_level => 1 } }
         31, 32 ),
  ]);
  $client = FakeClient->new(responses => {
    empire_status => { essentia => 100 },
    body_status => { happiness => 1000 },
    trade_stored_resources => { resources => {} },
    send_ship => sub {
      my ($self, $ship_id, $target) = @_;
      return { ship => { id => $ship_id, date_arrives => future_stamp(time() + 7200) } };
    },
  });

  my $db_dir = tempdir(CLEANUP => 1);
  my $db_path = File::Spec->catfile($db_dir, 'stars.db');
  my $dbh = DBI->connect("dbi:SQLite:dbname=$db_path", undef, undef, { RaiseError => 1 });
  $dbh->do('create table stars (id int primary key, x int, y int)');
  $dbh->do('create table orbitals (star_id int, orbit int, x int, y int,'
           .' last_checked datetime, last_scanned datetime, primary key (star_id, orbit))');
  $dbh->do('insert into stars values (1, 5, 5)');
  $dbh->do('insert into stars values (2, 7, 7)');
  $dbh->do('insert into stars values (3, 300, 300)');
  my $fresh = strftime('%Y-%m-%d %H:%M:%S', gmtime(time() - 10 * 86400));
  my $stale = strftime('%Y-%m-%d %H:%M:%S', gmtime(time() - 40 * 86400));
  $dbh->do('insert into orbitals values (1, 1, 50, 50, ?, null)', {}, $fresh);
  $dbh->do('insert into orbitals values (2, 1, 60, 60, ?, null)', {}, $stale);
  $dbh->do('insert into orbitals values (3, 1, 150, 150, null, ?)', {}, $fresh);
  $dbh->do('insert into orbitals values (3, 2, 160, 160, null, ?)', {}, $stale);
  $dbh->disconnect;
  reset_star_db($db_path);

  my $mission = {
    id => 34, name => 'Mixed Freshness', description => 'x',
    objectives => [
      '1 Send Probe to Fresh Star (5,5).',
      '1 Send Probe to Stale Star (7,7).',
      '1 Send Scanner to Fresh Body (150,150).',
      '1 Send Scanner to Stale Body (160,160).',
      '1 Send Scanner to Unknown Body (99,99).',
    ],
    rewards => ['1 Lost City of Tyleon (A) level 1 plan'],
    max_university_level => 20, date_posted => 'y',
  };
  my $entry = {
    rec => record_instance($missions_dir, $mission, 10, 100),
    mission => $mission,
    on => [ { body_id => 10, building_id => 100 } ],
    class => 'lcot',
  };
  fulfill_missions([$entry], { 10 => { plans => [] } });

  my @sends = $client->calls_for('send_ship');
  is(scalar @sends, 3, 'only the movements without recent evidence are sent');
  my @targets = sort { $a->[0] <=> $b->[0] || $a->[1] <=> $b->[1] }
                map { [$_->[2]{x}, $_->[2]{y}] } @sends;
  is_deeply(\@targets, [ [7, 7], [99, 99], [160, 160] ],
            'stale and unknown targets dispatched');
  my @skips = grep { $_->{action} eq 'db_skip' } @{$entry->{rec}{actions}};
  is(scalar @skips, 2, 'one db_skip action per freshly evidenced movement');
  is(scalar(grep { $_->{ship_type} eq 'probe' } @skips), 1, 'the fresh star was skipped');
  is(scalar(grep { $_->{ship_type} eq 'scanner' } @skips), 1, 'the fresh scan was skipped');

  # A second run neither re-sends nor re-records the skips.
  fulfill_missions([$entry], { 10 => { plans => [] } });
  is(scalar $client->calls_for('send_ship'), 3, 'no additional sends on the second run');
  is(scalar(grep { $_->{action} eq 'db_skip' } @{$entry->{rec}{actions}}), 2,
     'db_skip actions are not duplicated across runs');

  $star_db->disconnect if $star_db;
  reset_star_db();
  restore_transmute_state($saved);
  %body_coords = %$saved_coords;
};

subtest 'a 1013 shortfall sends when nothing was ever sent' => sub {
  plan tests => 2;
  my $saved = save_transmute_state();
  my $saved_coords = { %body_coords };
  $noaction = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  reset_star_db();
  %transporter_for = ();
  %trade_for = ();
  %ports_for = ();
  %excluded = ();
  %yards_for = ();
  %body_name = (10 => 'Alpha');
  %body_coords = (10 => [0, 0]);
  %ships_by_body = (10 => [
    { id => 11, name => 'Probe', type => 'probe', task => 'Docked',
      speed => 100, stealth => 0, hold_size => 0, combat => 0, berth_level => 1 },
  ]);
  $client = FakeClient->new(responses => {
    empire_status => { essentia => 100 },
    send_ship => sub {
      my ($self, $ship_id, $target) = @_;
      return { ship => { id => $ship_id, date_arrives => future_stamp(time() + 7200) } };
    },
  });

  my $mission = {
    id => 35, name => 'Never Sent', description => 'x',
    objectives => [], rewards => [], max_university_level => 20, date_posted => 'y',
  };
  my $entry = {
    rec => record_instance($missions_dir, $mission, 10, 100),
    mission => $mission,
    on => [ { body_id => 10, building_id => 100 } ],
    class => 'other',
  };
  handle_fleet_shortfall($entry, 'No Probe has arrived at Sol (10,-20) recently.',
                         { %ships_by_body });

  my @sends = $client->calls_for('send_ship');
  is(scalar @sends, 1, 'the server-named target gets a ship with no prior send');
  is($sends[0][1], 11, 'sent from the body holding the docked probe');

  restore_transmute_state($saved);
  %body_coords = %$saved_coords;
};

subtest 'a 1013 shortfall waits for a ship already in transit' => sub {
  plan tests => 1;
  my $saved = save_transmute_state();
  my $saved_coords = { %body_coords };
  $noaction = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  reset_star_db();
  %transporter_for = ();
  %trade_for = ();
  %ports_for = ();
  %excluded = ();
  %yards_for = ();
  %body_name = (10 => 'Alpha');
  %body_coords = (10 => [0, 0]);
  %ships_by_body = (10 => [
    { id => 12, name => 'Probe', type => 'probe', task => 'Travelling',
      to => { name => 'Sol', x => 10, y => -20 } },
  ]);
  $client = FakeClient->new(responses => {
    empire_status => { essentia => 100 },
    send_ship => sub {
      my ($self, $ship_id, $target) = @_;
      return { ship => { id => $ship_id, date_arrives => future_stamp(time() + 7200) } };
    },
  });

  my $mission = {
    id => 36, name => 'In Transit', description => 'x',
    objectives => [], rewards => [], max_university_level => 20, date_posted => 'y',
  };
  my $entry = {
    rec => record_instance($missions_dir, $mission, 10, 100),
    mission => $mission,
    on => [ { body_id => 10, building_id => 100 } ],
    class => 'other',
  };
  handle_fleet_shortfall($entry, 'No Probe has arrived at Sol (10,-20) recently.',
                         { %ships_by_body });

  is(scalar $client->calls_for('send_ship'), 0, 'no duplicate send while one is in flight');

  restore_transmute_state($saved);
  %body_coords = %$saved_coords;
};

subtest 'a 1013 shortfall resends after a passed ETA' => sub {
  plan tests => 1;
  my $saved = save_transmute_state();
  my $saved_coords = { %body_coords };
  $noaction = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  reset_star_db();
  %transporter_for = ();
  %trade_for = ();
  %ports_for = ();
  %excluded = ();
  %yards_for = ();
  %body_name = (10 => 'Alpha');
  %body_coords = (10 => [0, 0]);
  %ships_by_body = (10 => [
    { id => 11, name => 'Probe', type => 'probe', task => 'Docked',
      speed => 100, stealth => 0, hold_size => 0, combat => 0, berth_level => 1 },
  ]);
  $client = FakeClient->new(responses => {
    empire_status => { essentia => 100 },
    send_ship => sub {
      my ($self, $ship_id, $target) = @_;
      return { ship => { id => $ship_id, date_arrives => future_stamp(time() + 7200) } };
    },
  });

  my $mission = {
    id => 37, name => 'Stale Arrival', description => 'x',
    objectives => [], rewards => [], max_university_level => 20, date_posted => 'y',
  };
  my $entry = {
    rec => record_instance($missions_dir, $mission, 10, 100),
    mission => $mission,
    on => [ { body_id => 10, building_id => 100 } ],
    class => 'other',
  };
  record_action($entry->{rec}, { action => 'send', ship_type => 'probe',
                                x => 10, y => -20, eta => time() - 100, result => 'ok' });
  handle_fleet_shortfall($entry, 'No Probe has arrived at Sol (10,-20) recently.',
                         { %ships_by_body });

  is(scalar $client->calls_for('send_ship'), 1, 'a passed-ETA arrival is resent');

  restore_transmute_state($saved);
  %body_coords = %$saved_coords;
};

subtest 'missing ship blockers are reported once per type per run' => sub {
  plan tests => 3;
  my $saved = save_transmute_state();
  my $saved_coords = { %body_coords };
  $noaction = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  reset_star_db();
  %transporter_for = ();
  %trade_for = ();
  %ports_for = ();
  %excluded = ();
  %body_name = (10 => 'Alpha');
  %body_coords = (10 => [0, 0]);
  %ships_by_body = (10 => []);
  %yards_for = (10 => [500]);
  $client = FakeClient->new(responses => {
    empire_status => { essentia => 100 },
    body_status => { happiness => 1000 },
    trade_stored_resources => { resources => {} },
    yard_buildable => { buildable => { probe => { can => 1 } } },
  });

  my $mission = {
    id => 38, name => 'Two Probes', description => 'x',
    objectives => [ '1 Send Probe to Sol (10,-20).', '1 Send Probe to Luna (30,-40).' ],
    rewards => ['1 Lost City of Tyleon (A) level 1 plan'],
    max_university_level => 20, date_posted => 'y',
  };
  my $entry = {
    rec => record_instance($missions_dir, $mission, 10, 100),
    mission => $mission,
    on => [ { body_id => 10, building_id => 100 } ],
    class => 'lcot',
  };
  fulfill_missions([$entry], { 10 => { plans => [] } });

  is(scalar $client->calls_for('yard_buildable'), 1,
     'one buildability sweep per ship type per run');
  my @blockers = grep { $_->{action} eq 'blocker'
                        && ($_->{note} // '') =~ /no docked probe anywhere/ }
                      @{$entry->{rec}{actions}};
  is(scalar @blockers, 2, 'each unmet movement still records its blocker');
  like($blockers[0]{note}, qr/shipbuild probe/, 'the note suggests a queue line');

  %yards_for = ();
  restore_transmute_state($saved);
  %body_coords = %$saved_coords;
};

subtest 'a sent ship counts as in transit for duplicate movements' => sub {
  plan tests => 3;
  my $saved = save_transmute_state();
  my $saved_coords = { %body_coords };
  $noaction = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  %transporter_for = ();
  %trade_for = ();
  %ports_for = ();
  %excluded = ();
  %body_name = (10 => 'Alpha');
  %body_coords = (10 => [10, -20]);
  %ships_by_body = (10 => [
    { id => 11, name => 'Probe', type => 'probe', task => 'Docked',
      speed => 100, stealth => 0, hold_size => 0, combat => 0, berth_level => 1 },
  ]);
  $client = FakeClient->new(responses => {
    empire_status => { essentia => 100 },
    body_status => { happiness => 1000 },
    trade_stored_resources => { resources => {} },
    send_ship => sub {
      my ($self, $ship_id, $target) = @_;
      return { ship => { id => $ship_id, date_arrives => future_stamp(time() + 7200) } };
    },
    mission_complete => { status => {} },
  });

  my $movement = '1 Send Probe to Sol (10,-20).';
  my $mission1 = {
    id => 33, name => 'First Arrival', description => 'x',
    objectives => [ $movement ],
    rewards => ['1 Lost City of Tyleon (A) level 1 plan'],
    max_university_level => 20, date_posted => 'y',
  };
  my $mission2 = {
    id => 34, name => 'Second Arrival', description => 'x',
    objectives => [ $movement ],
    rewards => ['1 Lost City of Tyleon (B) level 1 plan'],
    max_university_level => 20, date_posted => 'y',
  };
  my $entry1 = {
    rec => record_instance($missions_dir, $mission1, 10, 100),
    mission => $mission1,
    on => [ { body_id => 10, building_id => 100 } ],
    class => 'lcot',
  };
  my $entry2 = {
    rec => record_instance($missions_dir, $mission2, 10, 100),
    mission => $mission2,
    on => [ { body_id => 10, building_id => 100 } ],
    class => 'lcot',
  };
  fulfill_missions([$entry1, $entry2], { 10 => { plans => [] } });

  my @sends = $client->calls_for('send_ship');
  is(scalar @sends, 1, 'the second mission reuses the ship already in transit');
  is(scalar(grep { ($_->{task} || '') eq 'Travelling' } @{$ships_by_body{10}}), 1,
     'the sent ship is Travelling in the snapshot');
  is(scalar $client->calls_for('mission_complete'), 1,
     'the second mission defers to complete_mission for the shared arrival');

  restore_transmute_state($saved);
  %body_coords = %$saved_coords;
};

subtest 'transfers push trade ships with token cargo' => sub {
  my %trade_types = Client::trade_ship_types();
  plan skip_all => 'no local lacuna_server clone for trade ship types' unless %trade_types;
  plan tests => 6;
  my $saved = save_transmute_state();
  my $saved_coords = { %body_coords };
  $noaction = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  %transporter_for = ();
  %trade_for = (10 => 501);
  %ports_for = (20 => [10]);
  %excluded = ();
  %body_name = (10 => 'Source', 20 => 'Anchor');
  %ships_by_body = (
    10 => [
      { id => 21, name => 'Dory', type => 'dory', task => 'Docked',
        speed => 100, stealth => 0, hold_size => 400, combat => 0, berth_level => 1 },
      { id => 22, name => 'Dory', type => 'dory', task => 'Docked',
        speed => 100, stealth => 0, hold_size => 400, combat => 0, berth_level => 1 },
    ],
    20 => [],
  );
  $client = FakeClient->new(responses => {
    empire_status => { essentia => 100 },
    body_status => { happiness => 1000 },
    trade_stored_resources => { resources => {} },
    port_all_ships => { ships => [] },
    trade_push => { ship => { date_arrives => future_stamp(time() + 7200) } },
  });

  my $objective = '1 Dory (speed >= 1, stealth >= 0, hold size >= 100, combat >= 0, berth >= 1)';
  my $entry_for = sub {
    my $id = shift;
    my $mission = {
      id => $id, name => "Dory Want $id", description => 'x',
      objectives => [ $objective ],
      rewards => ['1 Lost City of Tyleon (A) level 1 plan'],
      max_university_level => 20, date_posted => 'y',
    };
    return {
      rec => record_instance($missions_dir, $mission, 20, 200),
      mission => $mission,
      on => [ { body_id => 20, building_id => 200 } ],
      class => 'lcot',
    };
  };
  my $entry1 = $entry_for->(41);
  my $entry2 = $entry_for->(42);
  fulfill_missions([$entry1, $entry2], { 10 => { plans => [] }, 20 => { plans => [] } });

  is(scalar $client->calls_for('send_ship'), 0,
     'transfers never use the space port send command');
  my @pushes = $client->calls_for('trade_push');
  is(scalar @pushes, 2, 'one trade push per mission');
  is_deeply([ map { [ $_->[1], $_->[2], $_->[3], $_->[4] ] } @pushes ],
            [ [501, 20, [{ type => 'water', quantity => 1 }], { ship_id => 21, stay => 1 }],
              [501, 20, [{ type => 'water', quantity => 1 }], { ship_id => 22, stay => 1 }] ],
            'each dory pushes a token cargo of its own and stays at the anchor');
  is_deeply([ sort { $a <=> $b } map { $_->[4]{ship_id} } @pushes ], [21, 22],
            'the second mission takes the other docked dory, not the one in flight');
  is(scalar(grep { ($_->{task} || '') eq 'Travelling' } @{$ships_by_body{10}}), 2,
     'transferred ships leave the docked snapshot');
  is(scalar $client->calls_for('mission_complete'), 0,
     'completion deferred until the transfers arrive');

  restore_transmute_state($saved);
  %body_coords = %$saved_coords;
};

subtest 'non-trade ships ride as cargo on trade ships' => sub {
  my %trade_types = Client::trade_ship_types();
  plan skip_all => 'no local lacuna_server clone for trade ship types' unless %trade_types;
  plan tests => 6;
  my $saved = save_transmute_state();
  my $saved_coords = { %body_coords };
  $noaction = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  %transporter_for = ();
  %trade_for = (10 => 501);
  %ports_for = (20 => [10]);
  %excluded = ();
  %body_name = (10 => 'Source', 20 => 'Anchor');
  my ($trade_type) = sort keys %trade_types;
  %ships_by_body = (
    10 => [
      { id => 31, name => 'Scanner', type => 'scanner', task => 'Docked',
        speed => 100, stealth => 0, hold_size => 0, combat => 0, berth_level => 1 },
      { id => 32, name => 'Hauler', type => $trade_type, task => 'Docked',
        speed => 100, stealth => 0, hold_size => 100000, combat => 0, berth_level => 1 },
    ],
    20 => [],
  );
  $client = FakeClient->new(responses => {
    empire_status => { essentia => 100 },
    body_status => { happiness => 1000 },
    trade_stored_resources => { resources => {} },
    port_all_ships => { ships => [] },
    trade_push => { ship => { date_arrives => future_stamp(time() + 7200) } },
  });

  my $mission = {
    id => 61, name => 'Scanner Shuttle', description => 'x',
    objectives => [ '1 Scanner (speed >= 1, stealth >= 0, hold size >= 0, combat >= 0, berth >= 1)' ],
    rewards => ['1 Lost City of Tyleon (A) level 1 plan'],
    max_university_level => 20, date_posted => 'y',
  };
  my $entry = {
    rec => record_instance($missions_dir, $mission, 20, 200),
    mission => $mission,
    on => [ { body_id => 20, building_id => 200 } ],
    class => 'lcot',
  };
  fulfill_missions([$entry], { 10 => { plans => [] }, 20 => { plans => [] } });

  is(scalar $client->calls_for('send_ship'), 0, 'no space port send for the relocation');
  my @pushes = $client->calls_for('trade_push');
  is(scalar @pushes, 1, 'one trade push carries the scanner');
  is_deeply($pushes[0][3], [ { type => 'ship', ship_id => 31 } ],
            'the scanner rides as cargo taking 50000 hold space');
  is_deeply($pushes[0][4], { ship_id => 32, stay => 0 },
            'the hauling trade ship returns home');
  is(scalar(grep { ($_->{task} || '') eq 'Travelling' } @{$ships_by_body{10}}), 2,
     'scanner and hauler both leave the docked snapshot');
  is(scalar $client->calls_for('mission_complete'), 0,
     'completion deferred until the scanner arrives');

  restore_transmute_state($saved);
  %body_coords = %$saved_coords;
};

subtest 'carried ships strand without a 50k hold carrier' => sub {
  my %trade_types = Client::trade_ship_types();
  plan skip_all => 'no local lacuna_server clone for trade ship types' unless %trade_types;
  plan tests => 3;
  my $saved = save_transmute_state();
  my $saved_coords = { %body_coords };
  $noaction = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  %transporter_for = ();
  %trade_for = (10 => 501);
  %ports_for = (20 => [10]);
  %excluded = ();
  %body_name = (10 => 'Source', 20 => 'Anchor');
  %ships_by_body = (
    10 => [
      { id => 31, name => 'Scanner', type => 'scanner', task => 'Docked',
        speed => 100, stealth => 0, hold_size => 0, combat => 0, berth_level => 1 },
      { id => 33, name => 'Dory', type => 'dory', task => 'Docked',
        speed => 100, stealth => 0, hold_size => 400, combat => 0, berth_level => 1 },
    ],
    20 => [],
  );
  $client = FakeClient->new(responses => {
    empire_status => { essentia => 100 },
    body_status => { happiness => 1000 },
    trade_stored_resources => { resources => {} },
    port_all_ships => { ships => [] },
    trade_push => { ship => { date_arrives => future_stamp(time() + 7200) } },
  });

  my $mission = {
    id => 71, name => 'Scanner Stranded', description => 'x',
    objectives => [ '1 Scanner (speed >= 1, stealth >= 0, hold size >= 0, combat >= 0, berth >= 1)' ],
    rewards => ['1 Lost City of Tyleon (A) level 1 plan'],
    max_university_level => 20, date_posted => 'y',
  };
  my $entry = {
    rec => record_instance($missions_dir, $mission, 20, 200),
    mission => $mission,
    on => [ { body_id => 20, building_id => 200 } ],
    class => 'lcot',
  };
  fulfill_missions([$entry], { 10 => { plans => [] }, 20 => { plans => [] } });

  is(scalar $client->calls_for('trade_push'), 0,
     'no push without a carrier big enough to hold a ship');
  my ($stranded) = grep { $_->{action} eq 'transfer'
                          && ($_->{result} // '') =~ /no docked trade ship with 50000/ }
                        @{$entry->{rec}{actions}};
  ok($stranded, 'stranding recorded for diagnosis');
  is(scalar(grep { ($_->{task} || '') eq 'Travelling' } @{$ships_by_body{10}}), 0,
     'nothing leaves without a carrier');

  restore_transmute_state($saved);
  %body_coords = %$saved_coords;
};

subtest 'pushes mark the trade ship in flight at the source' => sub {
  my %trade_types = Client::trade_ship_types();
  plan skip_all => 'no local lacuna_server clone for trade ship types' unless %trade_types;
  plan tests => 4;
  my $saved = save_transmute_state();
  my $saved_coords = { %body_coords };
  $noaction = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  %transporter_for = ();
  %ports_for = ();
  %excluded = ();
  %body_name = (10 => 'Source', 20 => 'Anchor');
  %trade_for = (10 => 501);
  my ($trade_type) = sort keys %trade_types;
  %ships_by_body = (
    10 => [
      { id => 31, name => 'Hauler', type => $trade_type, task => 'Docked',
        speed => 100, stealth => 0, hold_size => 1000, combat => 0, berth_level => 1 },
    ],
    20 => [],
  );
  $client = FakeClient->new(responses => {
    empire_status => { essentia => 100 },
    body_status => { happiness => 1000 },
    trade_stored_resources => { resources => {} },
    glyph_list => sub {
      my ($self, $body_id) = @_;
      return { glyphs => $body_id == 10
               ? [ { name => 'anthracite', quantity => 5 } ]
               : [] };
    },
    trade_push => { ship => { date_arrives => future_stamp(time() + 7200) } },
  });

  my $entry_for = sub {
    my $id = shift;
    my $mission = {
      id => $id, name => "Glyph Grab $id", description => 'x',
      objectives => [ '2 anthracite glyph' ],
      rewards => ['1 Lost City of Tyleon (A) level 1 plan'],
      max_university_level => 20, date_posted => 'y',
    };
    return {
      rec => record_instance($missions_dir, $mission, 20, 200),
      mission => $mission,
      on => [ { body_id => 20, building_id => 200 } ],
      class => 'lcot',
    };
  };
  my $entry1 = $entry_for->(51);
  my $entry2 = $entry_for->(52);
  fulfill_missions([$entry1, $entry2], { 10 => { plans => [] }, 20 => { plans => [] } });

  is(scalar $client->calls_for('trade_push'), 1,
     'only one push; the second mission does not re-pick the in-flight hauler');
  is($ships_by_body{10}[0]{task}, 'Travelling',
     'the pushed hauler leaves the docked snapshot');
  my ($blocker) = grep { $_->{action} eq 'blocker'
                         && ($_->{note} // '') =~ /short 2 anthracite glyphs/ }
                       @{$entry2->{rec}{actions}};
  ok($blocker, 'the second mission reports the glyph shortfall honestly');
  is(scalar $client->calls_for('mission_complete'), 0,
     'completion deferred until the glyphs arrive');

  restore_transmute_state($saved);
  %body_coords = %$saved_coords;
};

subtest 'mission band derivation' => sub {
  plan tests => 5;
  is(mission_band_for(9),  10, 'tech level 9 rounds up to the 10 band');
  is(mission_band_for(10), 10, 'tech level 10 stays in the 10 band');
  is(mission_band_for(11), 20, 'tech level 11 opens the 20 band');
  is(mission_band_for(20), 20, 'tech level 20 stays in the 20 band');
  is(mission_band_for(0),  10, 'a missing tech level defaults to the 10 band');
};

sub churn_state {
  my (%args) = @_;
  my $saved = save_transmute_state();
  my $saved_missions = $server_mission_dir;
  $noaction = 0;
  $quiet = 1;
  $missions_dir = tempdir(CLEANUP => 1);
  $server_mission_dir = tempdir(CLEANUP => 1);
  %glyph_halls_cache = ();
  %transporter_for = ();
  %trade_for = ();
  %ports_for = ();
  %excluded = ();
  %body_name = (10 => 'Alpha');
  %body_coords = (10 => [10, -20]);
  %ships_by_body = (10 => [], 20 => []);
  %run_tally = ();
  %line_emitted = ();
  %vended_objectives = ();
  %completed_on = ();
  $mission_band_max = mission_band_for(9);
  return ($saved, $saved_missions);
}

sub junk_mission {
  my ($id, $maxul) = @_;
  return {
    id => $id, name => "Junk $id", description => 'x',
    objectives => ['100 gold'],
    rewards => ['100 lapis'],
    max_university_level => $maxul, date_posted => 'y',
  };
}

sub lcot_probe_mission {
  my ($id) = @_;
  return {
    id => $id, name => "Tyleon Dig $id", description => 'x',
    objectives => ['    1 Send Probe to Sol (10,-20).'],
    rewards => ['1 Lost City of Tyleon (A) level 1 plan'],
    max_university_level => 10, date_posted => 'y',
  };
}

subtest 'churn skips junk until every slot is worthwhile' => sub {
  plan tests => 6;
  my ($saved, $saved_missions) = churn_state();
  my @missions = (junk_mission(11, 9), junk_mission(12, 9), lcot_probe_mission(13));
  my %skipped;
  $client = FakeClient->new(responses => {
    mission_list => sub {
      my ($self, $building_id) = @_;
      return { missions => [ grep { !$skipped{$_->{id}} } @missions ] };
    },
    mission_skip => sub {
      my ($self, $building_id, $mission_id) = @_;
      $skipped{$mission_id} = 1;
      return { status => {} };
    },
  });

  my ($vended, $fresh) = churn_missions(
    [ { body_id => 10, building_id => 500 } ],
    union_needed(), prioritized_objectives({}), {}, ['A' .. 'I']);

  is(scalar $client->calls_for('mission_skip'), 2, 'both junk missions skipped');
  is(scalar $client->calls_for('mission_list'), 2,
     'relisted once after the skips; the all-worthwhile list stops the loop');
  is_deeply([ sort keys %$vended ], [13], 'only the worthwhile mission survives');
  is_deeply($fresh->{500}, [13], 'the final list holds only the worthwhile mission');
  is($run_tally{'skipped'}, 2, 'skips tallied for the run summary');
  my ($skip_call) = $client->calls_for('mission_skip');
  is_deeply([$skip_call->[1], $skip_call->[2]], [500, 11],
            'junk skipped in list order through the Mission Command');

  restore_transmute_state($saved);
  $server_mission_dir = $saved_missions;
};

subtest 'a mission over the band prevents the next relist' => sub {
  plan tests => 6;
  my ($saved, $saved_missions) = churn_state();
  my $over_band = {
    id => 12, name => 'Over Band', description => 'x',
    objectives => ['100 gold'],
    rewards => ['1 Snark (speed: 1, stealth: 0, hold size: 0, combat: 0, berth: 1)'],
    max_university_level => 15, date_posted => 'y',
  };
  my @missions = (junk_mission(11, 10), $over_band, lcot_probe_mission(13));
  $client = FakeClient->new(responses => {
    mission_list => { missions => \@missions },
    mission_skip => { status => {} },
  });

  my ($vended, $fresh) = churn_missions(
    [ { body_id => 10, building_id => 500 } ],
    union_needed(), prioritized_objectives({}), {}, ['A' .. 'I']);

  is(scalar $client->calls_for('mission_skip'), 1,
     'the visible junk is still processed and skipped');
  is(scalar $client->calls_for('mission_list'), 1,
     'seeing the over-band mission prevents the next relist');
  is_deeply([ sort keys %$vended ], [12, 13], 'kept missions stay vended');
  is($run_tally{'skipped'}, 1, 'one skip tallied');

  $quiet = 0;
  my $out = capture_stdout(sub { emit_leftover_lines($vended) });
  like($out, qr/missionary: Alpha: Over Band \(id 12\): -> kept/,
       'kept missions get their one line with no actions');
  my $out2 = capture_stdout(sub { emit_leftover_lines($vended) });
  is(scalar(() = $out2 =~ /Over Band/g), 0,
     'the line guard keeps it one line per mission across passes');

  restore_transmute_state($saved);
  $server_mission_dir = $saved_missions;
};

subtest 'churn stops below the rpc budget floor' => sub {
  plan tests => 2;
  my ($saved, $saved_missions) = churn_state();
  my @missions = (junk_mission(11, 9), lcot_probe_mission(13));
  $client = FakeClient->new(responses => {
    mission_list => { missions => \@missions },
    mission_skip => { status => {} },
  });
  $client->{total_calls} = $rpc_cap - 3;

  my ($vended, $fresh) = churn_missions(
    [ { body_id => 10, building_id => 500 } ],
    union_needed(), prioritized_objectives({}), {}, ['A' .. 'I']);

  is(scalar $client->calls_for('mission_skip'), 0,
     'no skips when the budget reserve cannot cover them');
  is(scalar $client->calls_for('mission_list'), 1,
     'one list only; the floor prevents the relist');

  restore_transmute_state($saved);
  $server_mission_dir = $saved_missions;
};

subtest 'a stale list cannot re-add a mission skipped this run' => sub {
  plan tests => 3;
  my ($saved, $saved_missions) = churn_state();
  my @missions = (junk_mission(11, 9), lcot_probe_mission(13));
  $client = FakeClient->new(responses => {
    mission_list => { missions => \@missions },
    mission_skip => { status => {} },
  });

  my ($vended, $fresh) = churn_missions(
    [ { body_id => 10, building_id => 500 },
      { body_id => 20, building_id => 600 } ],
    union_needed(), prioritized_objectives({}), {}, ['A' .. 'I']);

  is(scalar $client->calls_for('mission_skip'), 1,
     'the server-global skip is made once per run, not once per building');
  is(scalar $client->calls_for('mission_list'), 3,
     'relist after the skip, plus the other building; the stale junk is not re-skipped');
  is_deeply([ sort keys %$vended ], [13], 'the stale second list does not re-add the junk');

  restore_transmute_state($saved);
  $server_mission_dir = $saved_missions;
};

subtest 'rpc budget stop defers the remaining missions' => sub {
  plan tests => 5;
  my $saved = save_transmute_state();
  my $saved_coords = { %body_coords };
  my $saved_missions = $server_mission_dir;
  $noaction = 0;
  $quiet = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  $server_mission_dir = tempdir(CLEANUP => 1);
  %glyph_halls_cache = ();
  %transporter_for = ();
  %trade_for = (10 => 501);
  %ports_for = (20 => [10]);
  %excluded = ();
  %body_name = (10 => 'Source', 20 => 'Anchor');
  %run_tally = ();
  %line_emitted = ();
  %vended_objectives = ();
  %completed_on = ();
  %ships_by_body = (
    10 => [
      { id => 21, name => 'Dory', type => 'dory', task => 'Docked',
        speed => 100, stealth => 0, hold_size => 400, combat => 0, berth_level => 1 },
      { id => 22, name => 'Dory', type => 'dory', task => 'Docked',
        speed => 100, stealth => 0, hold_size => 400, combat => 0, berth_level => 1 },
    ],
    20 => [],
  );
  my %trade_types = Client::trade_ship_types();
  $client = FakeClient->new(responses => {
    empire_status => { essentia => 100 },
    body_status => { happiness => 1000 },
    trade_stored_resources => { resources => {} },
    port_all_ships => { ships => [] },
    trade_push => sub {
      LacunaRPCBudgetException->throw(api_method => 'trade/push_items');
    },
  });

  my $entry_for = sub {
    my $id = shift;
    my $mission = {
      id => $id, name => "Dory Want $id", description => 'x',
      objectives => [ '1 Dory (speed >= 1, stealth >= 0, hold size >= 100, combat >= 0, berth >= 1)' ],
      rewards => ['1 Lost City of Tyleon (A) level 1 plan'],
      max_university_level => 10, date_posted => 'y',
    };
    return {
      rec => record_instance($missions_dir, $mission, 20, 200),
      mission => $mission,
      on => [ { body_id => 20, building_id => 200 } ],
      class => 'lcot',
    };
  };
  my $entry1 = $entry_for->(81);
  my $entry2 = $entry_for->(82);
  my $out = capture_stdout(sub {
    fulfill_missions([$entry1, $entry2], { 10 => { plans => [] }, 20 => { plans => [] } });
  });

  is(scalar(() = $out =~ /-> deferred \(rpc budget\)/g), 2,
     'the aborted mission and every unstarted one get a deferred line');
  like($out, qr/missionary: Anchor: Dory Want 81 \(id 81\): -> deferred \(rpc budget\)/,
       'the aborted mission keeps its partial actions in its line');
  like($out, qr/missionary: Anchor: Dory Want 82 \(id 82\): -> deferred \(rpc budget\)/,
       'unstarted missions are deferred without processing');
  is($run_tally{'deferred (rpc budget)'}, 2, 'deferrals tallied for the summary');
  is(scalar $client->calls_for('trade_push'), 1,
     'the budget exception stops the dispatch loop after the first refusal');

  restore_transmute_state($saved);
  %body_coords = %$saved_coords;
  $server_mission_dir = $saved_missions;
};

subtest 'run summary counts the mission results' => sub {
  plan tests => 3;
  my $saved = save_transmute_state();
  $quiet = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  %run_tally = (
    'skipped'                     => 3,
    'completed'                   => 1,
    'waiting on arrivals'         => 2,
    'blocked waiting on resources' => 1,
  );
  %line_emitted = ();
  my $out = capture_stdout(sub { summary({}) });

  like($out,
       qr/summary: 7 missions this run: 3 skipped, 1 completed, 3 waiting \(1 blocked waiting on resources, 2 waiting on arrivals\)/,
       'skipped, completed, and waiting with a breakdown');
  like($out, qr/; rpc \d+\/\d+; outstanding LCOT letters: ABCDEFGHI/,
       'rpc usage and LCOT letters round out the summary');
  is(scalar(() = $out =~ /summary: /g), 1, 'one summary line');

  restore_transmute_state($saved);
};

subtest 'ship trades are judged by listed yards, not free docks' => sub {
  plan tests => 5;
  my $rates = { water => 500, ore => 2000, food => 5000, energy => 1000, waste => 500 };
  my $needed = union_needed(
    parse_items(['    1 Dory (speed >= 0, stealth >= 0, hold size >= 2,000, combat >= 0, berth >= 1)']));
  my $rewards    = parse_items(['    1 Dory (speed: 3,500, stealth: 2,150, hold size: 5,000, combat: 0, berth: 1)']);
  my $objectives = parse_items(['5,000 gold', '10,000 bauxite', '5,000 chromite', '10,000 goethite']);
  my $specs = { dory => [ { type => 'dory', quantity => 1, speed => 0, stealth => 0,
                            hold_size => 2000, combat => 0, berth_level => 1 } ] };
  my $context_for = sub {
    my ($hold) = @_;
    return {
      prioritized_consumed   => {},
      prioritized_ship_specs => $specs,
      rates                  => $rates,
      yard_buildable         => {
        dory => { buildable => 2, can_now => 0,
                  attributes => { speed => 1462, stealth => 4674, hold_size => $hold,
                                  combat => 0, berth_level => 1 },
                  build_time => 2.4 },
      },
    };
  };

  my ($class, $priority, $reason)
    = classification_for($rewards, $objectives, $needed, {}, $context_for->(15120));
  is($class, 'useless', 'the ROCK OUT trade is bad even with every dock busy');
  is($priority, 9, 'bad ship trade never prioritized');
  like($reason, qr/^bad trade: pays 15\.0h of accumulation for ships and resources worth 2\.4h/,
       'reason carries the pay-vs-build accounting');
  ok(should_skip('useless', $rewards, $objectives, $context_for->(15120)),
     'a listed-but-dock-blocked yard still makes the trade skippable');

  my ($keep_class) = classification_for($rewards, $objectives, $needed, {},
                                       $context_for->(400));
  is($keep_class, 'useful',
     'a spec-satisfying reward ship stays useful when yards cannot build the spec');
};

subtest 'missing ship note advises building when yards list the type' => sub {
  plan tests => 2;
  my $saved = save_transmute_state();
  my $saved_yards = { %yards_for };
  $missions_dir = tempdir(CLEANUP => 1);
  %yards_for = (10 => [77]);
  %missing_ship_reported = ();
  my $mission = {
    id => 91, name => 'Dory Hunt', description => 'x',
    objectives => ['5,000 gold'], rewards => ['5,000 lapis'],
    max_university_level => 10, date_posted => 'y',
  };
  my $entry = {
    rec => record_instance($missions_dir, $mission, 10, 700),
    mission => $mission,
    on => [ { body_id => 10, building_id => 700 } ],
    class => 'lcot',
  };
  $client = FakeClient->new(responses => {
    yard_buildable => { buildable => {
      dory => { can => 0,
                attributes => { speed => 1462, stealth => 4674, hold_size => 15120,
                                combat => 0, berth_level => 1 },
                cost => { food => 356, water => 711, energy => 3302, ore => 5588, waste => 508 } } } },
  });
  report_missing_ship_type('dory', $entry);
  my ($blocker) = grep { $_->{action} eq 'blocker' } @{$entry->{rec}{actions}};
  like($blocker->{note}, qr/add a 'shipbuild dory' queue line/,
       'a listed-but-dock-blocked yard still gets the build advice');

  %missing_ship_reported = ();
  my $mission2 = {
    id => 92, name => 'Snark Hunt', description => 'x',
    objectives => ['5,000 gold'], rewards => ['5,000 lapis'],
    max_university_level => 10, date_posted => 'y',
  };
  my $entry2 = {
    rec => record_instance($missions_dir, $mission2, 10, 700),
    mission => $mission2,
    on => [ { body_id => 10, building_id => 700 } ],
    class => 'lcot',
  };
  $client = FakeClient->new(responses => { yard_buildable => { buildable => {} } });
  report_missing_ship_type('snark', $entry2);
  my ($blocker2) = grep { $_->{action} eq 'blocker' } @{$entry2->{rec}{actions}};
  like($blocker2->{note}, qr/mission or the exchange/,
       'types no yard lists stay mission/exchange-only');

  %yards_for = %$saved_yards;
  restore_transmute_state($saved);
};

subtest 'closest_star_to picks the nearest star within cutoff' => sub {
  plan tests => 5;
  my $saved = save_transmute_state();
  my $db_file = File::Spec->catfile(tempdir(CLEANUP => 1), 'stars.db');
  my $dbh = DBI->connect("dbi:SQLite:dbname=$db_file", undef, undef,
                         { RaiseError => 1, PrintError => 0 });
  $dbh->do('create table stars (id int primary key, name text, x int, y int)');
  $dbh->do(q{insert into stars values (1, 'Alpha Centauri', 100, 100)});
  $dbh->do(q{insert into stars values (2, 'Barnard', 500, 500)});
  $dbh->disconnect;
  reset_star_db($db_file);

  my $star = closest_star_to(101, 101);
  is($star->{id}, 1, 'picks the closest star within cutoff');
  is($star->{name}, 'Alpha Centauri', 'returns star name');
  is($star->{x}, 100, 'returns star x');
  is($star->{y}, 100, 'returns star y');

  is(closest_star_to(900, 900), undef, 'returns undef when nothing is within cutoff');
  reset_star_db();
  restore_transmute_state($saved);
};

subtest 'scanner send pairs with an ingest probe when orbitals row is missing' => sub {
  plan tests => 6;
  my $saved = save_transmute_state();
  my $saved_coords = { %body_coords };
  $noaction = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  %transporter_for = ();
  %trade_for = ();
  %ports_for = ();
  %excluded = ();
  %yards_for = ();
  %body_name = (10 => 'Alpha');
  %body_coords = (10 => [0, 0]);
  %ships_by_body = (
    10 => [
      { id => 11, name => 'Scanner', type => 'scanner', task => 'Docked',
        speed => 100, stealth => 0, hold_size => 0, combat => 0, berth_level => 1 },
      { id => 12, name => 'Probe', type => 'probe', task => 'Docked',
        speed => 100, stealth => 0, hold_size => 0, combat => 0, berth_level => 1 },
    ],
  );
  $client = FakeClient->new(responses => {
    empire_status => { essentia => 100 },
    body_status => { happiness => 1000 },
    trade_stored_resources => { resources => {} },
    send_ship => sub {
      my ($self, $ship_id, $target) = @_;
      return { ship => { id => $ship_id, date_arrives => future_stamp(time() + 7200) } };
    },
  });

  my $db_dir = tempdir(CLEANUP => 1);
  my $db_path = File::Spec->catfile($db_dir, 'stars.db');
  my $dbh = DBI->connect("dbi:SQLite:dbname=$db_path", undef, undef, { RaiseError => 1 });
  $dbh->do('create table stars (id int primary key, name text, x int, y int)');
  $dbh->do('create table orbitals (x int, y int, star_id int, last_scanned datetime, last_checked datetime)');
  $dbh->do('insert into stars values (1, "Ett Powcco Pu", 516, -731)');
  $dbh->disconnect;
  reset_star_db($db_path);

  my $mission = {
    id => 40, name => 'Scan Ett Powcco Pu 2', description => 'x',
    objectives => [ '1 Send Scanner to Ett Powcco Pu 2 (518,-730).' ],
    rewards => ['1 Lost City of Tyleon (A) level 1 plan'],
    max_university_level => 20, date_posted => 'y',
  };
  my $entry = {
    rec => record_instance($missions_dir, $mission, 10, 100),
    mission => $mission,
    on => [ { body_id => 10, building_id => 100 } ],
    class => 'lcot',
  };
  my $result = send_fleet_movement($entry, { ship_type => 'scanner', target_name => 'Ett Powcco Pu 2',
                                           x => 518, y => -730 }, \%ships_by_body);

  is($result, 'sent', 'scanner dispatch succeeded');
  is(scalar $client->calls_for('send_ship'), 2, 'scanner send paired with an ingest probe');
  my @sends = $client->calls_for('send_ship');
  is_deeply([ $sends[0][1], $sends[0][2] ], [11, { x => 518, y => -730 }],
            'scanner goes to the mission target');
  is_deeply([ $sends[1][1], $sends[1][2] ], [12, { x => 516, y => -731 }],
            'probe goes to the system star');
  my ($probe_action) = grep { $_->{action} eq 'probe' } @{$entry->{rec}{actions}};
  ok($probe_action && $probe_action->{result} eq 'ok',
     'probe action recorded with star name');
  is_deeply([ $probe_action->{x}, $probe_action->{y} ], [516, -731],
            'probe action records star coordinates');

  reset_star_db();
  restore_transmute_state($saved);
  %body_coords = %$saved_coords;
};

subtest 'surveyor send pairs with an ingest probe when orbitals row is missing' => sub {
  plan tests => 3;
  my $saved = save_transmute_state();
  my $saved_coords = { %body_coords };
  $noaction = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  %transporter_for = ();
  %trade_for = ();
  %ports_for = ();
  %excluded = ();
  %yards_for = ();
  %body_name = (10 => 'Alpha');
  %body_coords = (10 => [0, 0]);
  %ships_by_body = (
    10 => [
      { id => 11, name => 'Surveyor', type => 'surveyor', task => 'Docked',
        speed => 100, stealth => 0, hold_size => 0, combat => 0, berth_level => 1 },
      { id => 12, name => 'Probe', type => 'probe', task => 'Docked',
        speed => 100, stealth => 0, hold_size => 0, combat => 0, berth_level => 1 },
    ],
  );
  $client = FakeClient->new(responses => {
    empire_status => { essentia => 100 },
    body_status => { happiness => 1000 },
    trade_stored_resources => { resources => {} },
    send_ship => sub {
      my ($self, $ship_id, $target) = @_;
      return { ship => { id => $ship_id, date_arrives => future_stamp(time() + 7200) } };
    },
  });

  my $db_dir = tempdir(CLEANUP => 1);
  my $db_path = File::Spec->catfile($db_dir, 'stars.db');
  my $dbh = DBI->connect("dbi:SQLite:dbname=$db_path", undef, undef, { RaiseError => 1 });
  $dbh->do('create table stars (id int primary key, name text, x int, y int)');
  $dbh->do('create table orbitals (x int, y int, star_id int, last_scanned datetime, last_checked datetime)');
  $dbh->do(q{insert into stars values (1, "Ett Powcco Pu", 516, -731)});
  $dbh->do(q{insert into stars values (2, "Another Star", 1000, 1000)});
  $dbh->disconnect;
  reset_star_db($db_path);

  my $mission = {
    id => 41, name => 'Survey Asteroid', description => 'x',
    objectives => [ '1 Send Surveyor to Asteroid Belt (518,-730).' ],
    rewards => ['1 Lost City of Tyleon (A) level 1 plan'],
    max_university_level => 20, date_posted => 'y',
  };
  my $entry = {
    rec => record_instance($missions_dir, $mission, 10, 100),
    mission => $mission,
    on => [ { body_id => 10, building_id => 100 } ],
    class => 'lcot',
  };
  my $result = send_fleet_movement($entry, { ship_type => 'surveyor', target_name => 'Asteroid Belt',
                                           x => 518, y => -730 }, \%ships_by_body);

  is($result, 'sent', 'surveyor dispatch succeeded');
  my @sends = $client->calls_for('send_ship');
  is(scalar @sends, 2, 'surveyor send paired with an ingest probe');
  is_deeply([ $sends[1][1], $sends[1][2] ],
            [12, { x => 516, y => -731 }], 'probe goes to the system star');

  reset_star_db();
  restore_transmute_state($saved);
  %body_coords = %$saved_coords;
};

subtest 'no probe when orbitals row already exists' => sub {
  plan tests => 3;
  my $saved = save_transmute_state();
  my $saved_coords = { %body_coords };
  $noaction = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  %transporter_for = ();
  %trade_for = ();
  %ports_for = ();
  %excluded = ();
  %yards_for = ();
  %body_name = (10 => 'Alpha');
  %body_coords = (10 => [0, 0]);
  %ships_by_body = (
    10 => [
      { id => 11, name => 'Scanner', type => 'scanner', task => 'Docked',
        speed => 100, stealth => 0, hold_size => 0, combat => 0, berth_level => 1 },
      { id => 12, name => 'Probe', type => 'probe', task => 'Docked',
        speed => 100, stealth => 0, hold_size => 0, combat => 0, berth_level => 1 },
    ],
  );
  $client = FakeClient->new(responses => {
    empire_status => { essentia => 100 },
    body_status => { happiness => 1000 },
    trade_stored_resources => { resources => {} },
    send_ship => sub {
      my ($self, $ship_id, $target) = @_;
      return { ship => { id => $ship_id, date_arrives => future_stamp(time() + 7200) } };
    },
  });

  my $db_dir = tempdir(CLEANUP => 1);
  my $db_path = File::Spec->catfile($db_dir, 'stars.db');
  my $dbh = DBI->connect("dbi:SQLite:dbname=$db_path", undef, undef, { RaiseError => 1 });
  $dbh->do('create table stars (id int primary key, name text, x int, y int)');
  $dbh->do('create table orbitals (x int, y int, star_id int, last_scanned datetime, last_checked datetime)');
  $dbh->do('insert into stars values (1, "Ett Powcco Pu", 516, -731)');
  $dbh->do('insert into orbitals values (518, -730, 1, null, null)');
  $dbh->disconnect;
  reset_star_db($db_path);

  my $mission = {
    id => 42, name => 'Scan Ett Powcco Pu 2 Again', description => 'x',
    objectives => [ '1 Send Scanner to Ett Powcco Pu 2 (518,-730).' ],
    rewards => ['1 Lost City of Tyleon (A) level 1 plan'],
    max_university_level => 20, date_posted => 'y',
  };
  my $entry = {
    rec => record_instance($missions_dir, $mission, 10, 100),
    mission => $mission,
    on => [ { body_id => 10, building_id => 100 } ],
    class => 'lcot',
  };
  my $result = send_fleet_movement($entry, { ship_type => 'scanner', target_name => 'Ett Powcco Pu 2',
                                           x => 518, y => -730 }, \%ships_by_body);

  is($result, 'sent', 'scanner dispatch succeeded');
  is(scalar $client->calls_for('send_ship'), 1, 'only the scanner is sent, no probe');
  is(scalar(grep { $_->{action} eq 'probe' } @{$entry->{rec}{actions}}), 0,
     'no probe action recorded when orbitals row exists');

  reset_star_db();
  restore_transmute_state($saved);
  %body_coords = %$saved_coords;
};

subtest 'probe already in transit to star suppresses new send' => sub {
  plan tests => 3;
  my $saved = save_transmute_state();
  my $saved_coords = { %body_coords };
  $noaction = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  %transporter_for = ();
  %trade_for = ();
  %ports_for = ();
  %excluded = ();
  %yards_for = ();
  %body_name = (10 => 'Alpha');
  %body_coords = (10 => [0, 0]);
  %ships_by_body = (
    10 => [
      { id => 11, name => 'Scanner', type => 'scanner', task => 'Docked',
        speed => 100, stealth => 0, hold_size => 0, combat => 0, berth_level => 1 },
      { id => 12, name => 'Probe', type => 'probe', task => 'Travelling',
        speed => 100, stealth => 0, hold_size => 0, combat => 0, berth_level => 1,
        to => { name => 'Ett Powcco Pu', x => 516, y => -731 } },
    ],
  );
  $client = FakeClient->new(responses => {
    empire_status => { essentia => 100 },
    body_status => { happiness => 1000 },
    trade_stored_resources => { resources => {} },
    send_ship => sub {
      my ($self, $ship_id, $target) = @_;
      return { ship => { id => $ship_id, date_arrives => future_stamp(time() + 7200) } };
    },
  });

  my $db_dir = tempdir(CLEANUP => 1);
  my $db_path = File::Spec->catfile($db_dir, 'stars.db');
  my $dbh = DBI->connect("dbi:SQLite:dbname=$db_path", undef, undef, { RaiseError => 1 });
  $dbh->do('create table stars (id int primary key, name text, x int, y int)');
  $dbh->do('create table orbitals (x int, y int, star_id int, last_scanned datetime, last_checked datetime)');
  $dbh->do('insert into stars values (1, "Ett Powcco Pu", 516, -731)');
  $dbh->disconnect;
  reset_star_db($db_path);

  my $mission = {
    id => 43, name => 'Scan Ett Powcco Pu 2 Again', description => 'x',
    objectives => [ '1 Send Scanner to Ett Powcco Pu 2 (518,-730).' ],
    rewards => ['1 Lost City of Tyleon (A) level 1 plan'],
    max_university_level => 20, date_posted => 'y',
  };
  my $entry = {
    rec => record_instance($missions_dir, $mission, 10, 100),
    mission => $mission,
    on => [ { body_id => 10, building_id => 100 } ],
    class => 'lcot',
  };
  my $result = send_fleet_movement($entry, { ship_type => 'scanner', target_name => 'Ett Powcco Pu 2',
                                           x => 518, y => -730 }, \%ships_by_body);

  is($result, 'sent', 'scanner dispatch succeeded');
  is(scalar $client->calls_for('send_ship'), 1, 'only the scanner is sent, no duplicate probe');
  is(scalar(grep { $_->{action} eq 'probe' } @{$entry->{rec}{actions}}), 0,
     'no probe action when one is already in transit');

  reset_star_db();
  restore_transmute_state($saved);
  %body_coords = %$saved_coords;
};

subtest 'no docked probe yields a soft note, not a blocker' => sub {
  plan tests => 3;
  my $saved = save_transmute_state();
  my $saved_coords = { %body_coords };
  $noaction = 0;
  $missions_dir = tempdir(CLEANUP => 1);
  %transporter_for = ();
  %trade_for = ();
  %ports_for = ();
  %excluded = ();
  %yards_for = ();
  %body_name = (10 => 'Alpha');
  %body_coords = (10 => [0, 0]);
  %ships_by_body = (
    10 => [
      { id => 11, name => 'Scanner', type => 'scanner', task => 'Docked',
        speed => 100, stealth => 0, hold_size => 0, combat => 0, berth_level => 1 },
    ],
  );
  $client = FakeClient->new(responses => {
    empire_status => { essentia => 100 },
    body_status => { happiness => 1000 },
    trade_stored_resources => { resources => {} },
    send_ship => sub {
      my ($self, $ship_id, $target) = @_;
      return { ship => { id => $ship_id, date_arrives => future_stamp(time() + 7200) } };
    },
  });

  my $db_dir = tempdir(CLEANUP => 1);
  my $db_path = File::Spec->catfile($db_dir, 'stars.db');
  my $dbh = DBI->connect("dbi:SQLite:dbname=$db_path", undef, undef, { RaiseError => 1 });
  $dbh->do('create table stars (id int primary key, name text, x int, y int)');
  $dbh->do('create table orbitals (x int, y int, star_id int, last_scanned datetime, last_checked datetime)');
  $dbh->do('insert into stars values (1, "Ett Powcco Pu", 516, -731)');
  $dbh->disconnect;
  reset_star_db($db_path);

  my $mission = {
    id => 44, name => 'Scan Without Probe', description => 'x',
    objectives => [ '1 Send Scanner to Ett Powcco Pu 2 (518,-730).' ],
    rewards => ['1 Lost City of Tyleon (A) level 1 plan'],
    max_university_level => 20, date_posted => 'y',
  };
  my $entry = {
    rec => record_instance($missions_dir, $mission, 10, 100),
    mission => $mission,
    on => [ { body_id => 10, building_id => 100 } ],
    class => 'lcot',
  };
  my $result = send_fleet_movement($entry, { ship_type => 'scanner', target_name => 'Ett Powcco Pu 2',
                                           x => 518, y => -730 }, \%ships_by_body);

  is($result, 'sent', 'scanner dispatch succeeded');
  my ($probe_action) = grep { $_->{action} eq 'probe' } @{$entry->{rec}{actions}};
  ok($probe_action && $probe_action->{result} =~ /error/,
     'probe action recorded as soft error');
  is(scalar(grep { $_->{action} eq 'blocker' } @{$entry->{rec}{actions}}), 0,
     'no blocker action for missing probe');

  reset_star_db();
  restore_transmute_state($saved);
  %body_coords = %$saved_coords;
};

done_testing();

