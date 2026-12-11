#!/usr/bin/perl
#
# This program manages the star database used by glyphinator
# It performs the following functions:
#
#  * Fill star db from probe data
#  * Merge a second db into the main one

use strict;

BEGIN {
  @INC = (@INC, ".", "local/lib/perl5");
}

use warnings;

use DBI;
use List::Util qw(first);
use Getopt::Long;
use Data::Dumper;
use POSIX qw(strftime);
use Text::CSV;

use Client;

my %opts;
GetOptions(\%opts,
    'h|help',
    'v|verbose',
    'q|quiet',
    'config=s',
    'db=s',
    'create-db',
    'upgrade',
    'merge-db=s',
    'planet=s@',
    'no-fetch',
    'no-vacuum',
    'oracle',
    'oracle-max-rpc=i', # default 1000
    'oracle-min-dist=i', # default 0
    'oracle-max-dist|oracle-distance=i', # default max distance from level
    'oracle-include=s', # LIKE pattern of star names to include, e.g. PTSU%
    'oracle-exclude=s', # LIKE pattern of star names to exclude, e.g. S.M.A%
    'scan-nearby',
    'scan-sectors=i',
    'load-stars:s',
    'all-sectors',
    'scan-mail',
    'noaction',
);

usage() if $opts{h};

my %do_planets;
if ($opts{planet}) {
    %do_planets = map { normalize_planet($_) => 1 } @{$opts{planet}};
}

my $client = Client->new(
    config => $opts{config} || "config.json",
);

no warnings 'once';
my $db_file = $opts{db} || "./stars.db";
my $star_db;
if (-f $db_file) {
    $star_db = DBI->connect("dbi:SQLite:$db_file")
        or die "Can't open star database $db_file: $DBI::errstr\n";
    $star_db->{RaiseError} = 1;
    $star_db->{PrintError} = 0;

    if ($opts{'upgrade'}) {
        upgrade_star_db();
    } else {
        # Check if db is current, if not, suggest upgrade
        my $ok = eval {
            $star_db->do('select station_id from orbitals limit 1');
            return 1;
        };
        unless ($ok) {
            die "Database is outdated, please specify --upgrade to continue\n";
        }
    }
} else {
    if ($opts{'create-db'}) {
        $star_db = DBI->connect("dbi:SQLite:$db_file")
            or die "Can't create star database $db_file: $DBI::errstr\n";
        $star_db->{RaiseError} = 1;
        $star_db->{PrintError} = 0;

        for my $sql (create_star_db_sql()) {
            $star_db->do($sql);
        }
        output("$db_file initialized\n");
    } else {
        die "No star database found.  Specify it with --db or use --create-db to create it.\n";
    }
}
$star_db->{AutoCommit} = 0;

if (defined($opts{'load-stars'})) {
    my $filename = $opts{'load-stars'} || 'stars.csv';
    unless (-f $filename) {
      system("wget --no-check-certificate -O $filename $client->{uri}.s3.amazonaws.com/stars.csv");
    }
    my $file;
    open($file, "<:encoding(utf8)", $filename) or die "Couldn't read $filename: $!\n";
    my $csv = Text::CSV->new({ binary => 1 }) or die "Cannot use CSV: ".Text::CSV->error_diag()."\n";
    my $headers = $csv->getline($file);
    my @missing = grep { my $n = $_; !grep { $n eq $_ } @$headers } qw(id x y name color zone);
    @missing and die "Columns missing from CSV: @missing\n";
    $csv->column_names(@$headers);
    my $star;
    while ($star = $csv->getline_hr($file)) {
        if (my $row = star_exists($star->{x}, $star->{y})) {
            if (($star->{checked_epoch}||0) > ($row->{checked_epoch}||0)) {
                update_star($star)
            }
        } else {
            insert_star($star);
        }
    }
    close($file);
}

if ($opts{'merge-db'}) {
    $star_db->{AutoCommit} = 1;
    $star_db->do('attach database ? as d2', {}, $opts{'merge-db'});
    $star_db->{AutoCommit} = 0;

    # Copy stars
    # LEFT JOIN is required: an inner join would exclude stars missing from
    # the target db, so they would never reach the insert path below.
    my $get_stars;
    my $ok = eval {
        $get_stars = $star_db->prepare(<<SQL);
select s2.*, strftime('%s', s2.last_checked) checked_epoch
from d2.stars s2
left join stars s1 on s1.id = s2.id
where s1.id is null
   or s2.last_checked > coalesce(s1.last_checked, 0)
SQL
        $get_stars->execute;
        return 1;
    };
    unless ($ok) {
        my $e = $@;
        if ($e =~ /no such column/) {
            output("$opts{'merge-db'} is outdated, it should be upgraded and re-fetched\n");
            $get_stars = $star_db->prepare(q{select *, 0 checked_epoch from d2.stars});
            $get_stars->execute;

        } else {
            die $e;
        }
    }
    while (my $star = $get_stars->fetchrow_hashref) {
        if (my $row = star_exists($star->{x}, $star->{y})) {
            if (($star->{checked_epoch}||0) > ($row->{checked_epoch}||0)) {
                update_star($star)
            }
        } else {
            insert_star($star);
        }
    }

    # Copy orbitals
    # LEFT JOIN is required: an inner join would exclude orbitals missing
    # from the target db, so they would never reach the insert path below.
    my $get_orbitals;
    $ok = eval {
        $get_orbitals = $star_db->prepare(<<SQL);
select o2.*, strftime('%s', o2.last_checked) checked_epoch
from d2.orbitals o2
left join orbitals o1 on o1.star_id = o2.star_id
    and o1.orbit = o2.orbit
where o1.star_id is null
   or o2.last_checked > coalesce(o1.last_checked, 0)
SQL
        $get_orbitals->execute;
        return 1;
    };
    unless ($ok) {
        my $e = $@;
        if ($e =~ /no such column/) {
            output("$opts{'merge-db'} is outdated, it should be upgraded and re-fetched\n");
            $get_orbitals = $star_db->prepare(q{select *, 0 checked_epoch from d2.orbitals});
            $get_orbitals->execute;

        } else {
            die $e;
        }
    }
    while (my $orbital = $get_orbitals->fetchrow_hashref) {
        # Check if it exists in the star db, and if so what its type is
        if (my $row = orbital_exists($orbital->{x}, $orbital->{y})) {
            if (($orbital->{checked_epoch}||0) >= ($row->{checked_epoch}||0)) {
                update_orbital( {
                    empire => { id => $orbital->{empire_id} },
                    (map { $_ => $orbital->{$_} } qw/body_id x y type name water size/),
                    ore => { map { $_ => $orbital->{$_} } ore_types() },
                    last_checked => $orbital->{last_checked},
                    image => $orbital->{subtype},
                    station => { id => $orbital->{station_id} },
                } );
            }
        } else {
            insert_orbital( {
                empire => { id =>  $orbital->{empire_id} },
                (map { $_ => $orbital->{$_} } qw/body_id star_id orbit x y type name water size/),
                ore => { map { $_ => $orbital->{$_} } ore_types() },
                last_checked => $orbital->{last_checked},
                image => $orbital->{subtype},
                station => { id => $orbital->{station_id} },
            } );
        }
    }

    $ok = eval {
        my $get_empires = $star_db->prepare('select * from d2.empires');
        $get_empires->execute;
        while (my $empire = $get_empires->fetchrow_hashref) {
            update_empire($empire);
        }
        return 1;
    };
    unless ($ok) {
        my $e = $@;
        if ($e =~ /no such table/) {
            output("$opts{'merge-db'} is outdated, it should be upgraded and re-fetched\n");
        }
        else {
            die $e;
        }
    }

    output("$db_file synchronized with $opts{'merge-db'}\n");
}

if ($opts{'scan-mail'}) {
    scan_mail_mode();
    exit;
}

my %probed;

if ($opts{'all-sectors'}) {
  my $x_values = $star_db->selectcol_arrayref('select distinct x from stars order by x');
  unless ($x_values && @$x_values) {
    output("We need to know where the stars are before scanning all sectors; try --load-stars first\n");
  }
  else {
    for my $x (@$x_values) {
      # if x1 and x2 are the same, the width is 0 (and hence less than 30*30)
      # Right?  Right!
      # if that gets fixed, change this to take advantage of the fact that
      # every 15 x units only have stars in one band of 3 values and one band
      # of 4 values, so get it all in 3x300 and 4x225 chunks (4800 total calls
      # instead of the 1400 here)
      for my $star ( @{ $client->map_get_stars( $x, -1500, $x, 1500 )->{'stars'} } ) {
        process_star($star);
      }
      $star_db->commit;
    }
  }
}
elsif ( ! $opts{'no-fetch'} ) {
  my $empire = $client->empire_status;

  # reverse hash, to key by name instead of id
  my %planets = map { $empire->{planets}{$_}, $_ } keys %{$empire->{planets}};

  # Scan each planet
  my @searchboxes;
  for my $planet_name ( keys %planets ) {
    if ( keys %do_planets ) {
      next unless $do_planets{ normalize_planet($planet_name) };
    }
    verbose("Inspecting $planet_name\n");

    # Load planet data
    my $result    = $client->body_buildings( $planets{$planet_name} );
    my $buildings = $result->{buildings};
    my $planet    = $result->{status}->{body};
    my @stars;
    my $obs = find_observatory($buildings);
    if ($obs) {
      my $probed_stars = $client->get_probed_stars($obs);
      push( @stars, @{ $probed_stars->{'stars'} } );
      $probed{$_->{id}}++ for @stars;
    }
    if ( $opts{'scan-nearby'} ) {
      my $sector_size = 30;
      my $sector_count = $opts{'scan-sectors'} || 1;
      verbose(   "Getting scan of systems within $sector_count"
               . " sectors of $planet->{'name'} \n" );
      my $x_min = $planet->{'x'} - ( $sector_size * ( $sector_count - 1 ) );
      my $x_max = $planet->{'x'} + ( $sector_size * $sector_count );
      my $y_min = $planet->{'y'} - ( $sector_size * ( $sector_count - 1 ) );
      my $y_max = $planet->{'y'} + ( $sector_size * $sector_count );
      for ( my $x = $x_min ; $x <= $x_max ; $x += $sector_size ) {

        for ( my $y = $y_min ; $y <= $y_max ; $y += $sector_size ) {
          my $cache_hit = 0;

          #warn "***DEBUG***: Checking 0..$#searchboxes\n";
        CHECKCACHE: for my $box (@searchboxes) {
            my ( $box_x_min, $box_x_max, $box_y_min, $box_y_max ) = @$box;

            #warn "***DEBUG*** Checking to see if [$x,$y] is inside"
            #  . " [$box_x_min,$box_y_min],[$box_x_max,$box_y_max]\n";
            if (     $box_x_min < $x
                 and $x < $box_x_max
                 and $box_y_min < $y
                 and $y < $box_y_max )
            {
              $cache_hit++;

              #warn "***DEBUG*** Cache Hit!\n";
              last CHECKCACHE;
            }
          }

          #warn "***DEBUG*** End cache check\n";
          if ($cache_hit) {
            verbose("Skipping search at $x, $y, it was already done.\n");
          } else {
            push(
                  @stars,
                  @{
                    $client->map_get_stars( $x - $sector_size,
                                            $y - $sector_size,
                                            $x, $y )->{'stars'}
                    }
            );
          }
        }
      }

      #warn "***DEBUG*** Adding to cache: [$x_min,$y_min], [$x_max,$y_max]\n";
      push @searchboxes, [ $x_min, $x_max, $y_min, $y_max ];
    }
    my %seen;
    @stars = grep { ! $seen{$_->{'name'}}++ } @stars;

    for my $star (@stars) {
      process_star($star);
    }
    $star_db->commit;
  }
}

{
  if ($opts{'oracle'}) {
    my $empire = $client->empire_status;
    my %planets = map { $empire->{planets}{$_}, $_ } keys %{$empire->{planets}};

    my $oracle_rpc = $opts{'oracle-max-rpc'} || 1000;
    for my $planet_name ( keys %planets ) {
      if ( keys %do_planets ) {
        next unless $do_planets{ normalize_planet($planet_name) };
      }
      my $result    = $client->body_buildings( $planets{$planet_name} );
      my $buildings = $result->{buildings};
      my $planet    = $result->{status}->{body};
      my $oracle = find_oracle($buildings);
      if ($oracle) {
        my @and;
        if (%probed) {
          push @and, q{id not in (} . join(',', sort { $a <=> $b } keys %probed) . q{)};
        }
        if ($opts{'oracle-include'}) {
          push @and, "name like '$opts{'oracle-include'}'";
        }
        if ($opts{'oracle-exclude'}) {
          push @and, "name not like '$opts{'oracle-exclude'}'";
        }
        my $dist = "(($planet->{x}-x)*($planet->{x}-x)+($planet->{y}-y)*($planet->{y}-y))";
        my $max_dist = $buildings->{$oracle}{level} * 10;
        if ($opts{'oracle-max-dist'} && $opts{'oracle-max-dist'} < $max_dist) {
          $max_dist = $opts{'oracle-max-dist'};
        }
        push @and, "$dist < @{[$max_dist**2]}";
        if ($opts{'oracle-min-dist'}) {
          push @and, "$dist >= @{[$opts{'oracle-min-dist'}**2]}";
        }
        my $sql = 'select id from stars where ' . join(' and ', @and) . ' order by ' . $dist;
        my $star_ids_sth = $star_db->prepare($sql);
        $star_ids_sth->execute();
        while ( my ($star_id) = $star_ids_sth->fetchrow_array ) {
          last if --$oracle_rpc < 0;
          my $get_star = eval { $client->call('oracleofanid', 'get_star', $oracle, $star_id) };
          if ($get_star) {
            my $star = $get_star->{star};
            $probed{$star->{id}}++;
            process_star($star);
            $star_db->commit;
          }
        }
      }
    }
  }
}


# SQLite can't vacuum in a transaction
unless ($opts{'no-vacuum'}) {
    verbose("Vacuuming database\n");
    $star_db->{AutoCommit} = 1;
    $star_db->do('vacuum');
}

unless ($opts{'no-fetch'}) {
    output("$db_file is now up-to-date with your probe data\n");
}

output("$client->{total_calls} api calls made.\n") if $client->{total_calls};
exit 0;

sub process_star {
  my ($star) = @_;
  if (my $row = star_exists($star->{x}, $star->{y})) {
    if ((($row->{name}||q{}) ne $star->{name})
        or (($row->{color}||q{}) ne $star->{color})
        or (($row->{zone}||q{}) ne $star->{zone})
        or ($star->{station} and (($row->{station_id}||q{}) ne $star->{station}{id})) ) {
      update_star($star)
    } else {
      mark_star_checked(@{$row}{qw/x y/});
    }
  } else {
    insert_star($star);
  }
  if ($star->{bodies} and @{$star->{bodies}}) {
    for my $body (@{$star->{bodies}}) {
      $body->{body_id} = $body->{id};
      if (my $row = orbital_exists($body->{x}, $body->{y})) {
        if ((($row->{type}||q{}) ne $body->{type})
            or (($row->{image}||q{}) ne $body->{image})
            or (($row->{body_id}||q{}) ne $body->{body_id})
            or (($row->{name}||q{}) ne $body->{name})
            or ($body->{empire} and ($row->{empire_id}||q{}) ne $body->{empire}{id})
            or (defined($body->{size}) and ($row->{size}||q{}) ne $body->{size}) 
            or ($body->{station} and ($row->{station_id}||q[]) ne $body->{station}{id}) ) {
          update_orbital($body);
        } else {
          mark_orbital_checked(@{$body}{qw/x y/});
        }
      } else {
        insert_orbital($body);
      }
    }
  }
}

sub ore_types {
    return qw{
            anthracite bauxite beryl chalcopyrite chromite fluorite galena goethite gold gypsum
            halite kerogen magnetite methane monazite rutile sulfur trona uraninite zircon
    };
}

{
    my $check_star;
    sub star_exists {
        my ($x, $y) = @_;
        $check_star ||= $star_db->prepare(q{select *, strftime('%s',last_checked) checked_epoch from stars where x = ? and y = ?});
        $check_star->execute($x, $y);
        my $row = $check_star->fetchrow_hashref;
        return $row;
    }
}

{
    my $insert_star;
    sub insert_star {
        my ($star) = @_;
        my ($id, $name, $x, $y, $color, $zone) = @{$star}{qw/id name x y color zone/};
        my $station_id = $star->{station} ? $star->{station}{id} : undef;
        my $when = $star->{last_checked} || strftime "%Y-%m-%d %T", gmtime;

        output("Inserting star $name at $x, $y\n");
        $insert_star ||= $star_db->prepare('insert into stars (id, name, x, y, color, zone, last_checked, station_id) values (?,?,?,?,?,?,?,?)');
        $insert_star->execute($id, $name, $x, $y, $color, $zone, $when, $station_id)
            or die "Can't insert star: " . $insert_star->errstr;
    }
}

{
    my $update_star;
    sub update_star {
        my ($star) = @_;
        my ($x, $y, $name, $color, $zone) = @{$star}{qw/x y name color zone/};
        my $station_id = $star->{station} ? $star->{station}{id} : undef;

        my $when = $star->{last_checked} || strftime "%Y-%m-%d %T", gmtime;

        output("Updating star at $x, $y to name $name, color $color, zone $zone\n");
        $update_star ||= $star_db->prepare(q{update stars set last_checked = ?, name = ?, color = ?, zone = ?, station_id = ? where x = ? and y = ?});
        $update_star->execute($when, $name, $color, $zone, $station_id, $x, $y);
    }
}

{
    my $star_checked;
    sub mark_star_checked {
        my ($x, $y) = @_;
        $star_checked ||= $star_db->prepare(q{update stars set last_checked = datetime('now') where x = ? and y = ?});
        $star_checked->execute($x, $y)
            or die "Can't mark star checked: " . $star_checked->errstr;
    }
}

{
    my $check_orbital;
    sub orbital_exists {
        my ($x, $y) = @_;

        $check_orbital ||= $star_db->prepare(q{select *, strftime('%s',last_checked) checked_epoch, subtype||'-'||orbit image from orbitals where x = ? and y = ?});
        $check_orbital->execute($x, $y);
        return $check_orbital->fetchrow_hashref;
    }
}

{
    my $insert_orbital;
    sub insert_orbital {
        my ($body) = @_;
        my @body_fields = qw{ body_id star_id orbit x y type name water size };
        output(sprintf  "Inserting %s at %d, %d\n", $body->{'type'}, $body->{'x'}, $body->{'y'});
        my $station_id = $body->{station} ? $body->{station}{id} : undef;

        my $when = $body->{last_checked} || strftime "%Y-%m-%d %T", gmtime;

        my $insert_statement =
            q{insert into orbitals (last_checked, }
            . join(", ",
                @body_fields, ore_types(),
                'empire_id', 'subtype', 'station_id'
            )
            . ') values (?,'
            . join(',', map { "?" } @body_fields, ore_types(), 'empire_id', 'subtype', 'station_id')
            . ')';

        my $subtype;
        if (defined $body->{'image'}) {
            ($subtype = $body->{'image'}) =~ s/-.*//;
        }
        my @insert_vars = (
            $when,
            ( map { $body->{$_} } @body_fields ),
            ( map { $body->{'ore'}->{$_} } ore_types() ),
            $body->{'empire'}->{'id'},
            $subtype,
            $station_id,
        );

        $insert_orbital ||= $star_db->prepare($insert_statement);
        $insert_orbital->execute(@insert_vars)
            or die( "Can't insert orbital: " . $insert_orbital->errstr);

        update_empire($body->{empire}) if $body->{empire} and $body->{empire}{name};
    }
}

{
    my $update_orbital;
    sub update_orbital {
        my ($body) = @_;

        my @body_fields = qw{ body_id type name x y water size };
        my $station_id = $body->{station} ? $body->{station}{id} : undef;
        output(sprintf  "Updating %s at %d, %d\n", $body->{'type'}, $body->{'x'}, $body->{'y'});

        my $when = $body->{last_checked} || strftime "%Y-%m-%d %T", gmtime;

        my $update_statement =
            join(", ",
                q{update orbitals set last_checked = ? },
                ( map { "$_ = ?" } @body_fields, ore_types() ),
                'empire_id = ?, subtype = ?, station_id = ?',
            )
            . ' where x = ? and y = ?';

        my @update_vars = (
            $when,
            ( map { $body->{$_} } @body_fields ),
            ( map { $body->{'ore'}->{$_} } ore_types() ),
        );
        my $subtype;
        if (defined $body->{'image'}) {
            ($subtype = $body->{'image'}) =~ s/-.*//;
        }
        push( @update_vars, $body->{'empire'}->{'id'}, $subtype, $station_id, $body->{'x'}, $body->{'y'} );
        $update_orbital ||= $star_db->prepare($update_statement);

        $update_orbital->execute(@update_vars)
            or die("Can't update orbital: " . $update_orbital->errstr);

        update_empire($body->{empire}) if $body->{empire} and $body->{empire}{name};
    }
}

sub update_empire {
    my $empire = shift;

    return unless defined $empire->{id};

    my $exists = $star_db->selectrow_hashref('select * from empires where id = ?', {}, $empire->{id});
    unless ($exists) {
        output("Inserting empire $empire->{name} ($empire->{id})\n");
        $star_db->do('insert into empires (id, name) values (?,?)', {}, $empire->{id}, $empire->{name});
    }
}

{
    my $orbital_checked;
    sub mark_orbital_checked {
        my ($x, $y) = @_;
        $orbital_checked ||= $star_db->prepare(q{update orbitals set last_checked = datetime('now') where x = ? and y = ?});
        $orbital_checked->execute($x, $y)
            or die "Can't mark orbital checked: " . $orbital_checked->errstr;
    }
}


sub normalize_planet {
    my ($planet_name) = @_;

    $planet_name =~ s/\W//g;
    $planet_name = lc($planet_name);
    return $planet_name;
}

sub find_observatory {
    my ($buildings) = @_;

    # Find an Observatory
    my $obs_id = first {
            $buildings->{$_}->{name} eq 'Observatory'
    } keys %$buildings;

    return if not $obs_id;
    return $obs_id;
}


sub find_oracle {
    my ($buildings) = @_;

    # Find an Oracle of Anid
    my $oracle_id = first {
            $buildings->{$_}->{name} eq 'Oracle of Anid'
    } keys %$buildings;

    return if not $oracle_id;
    return $oracle_id;
}


sub create_star_db_sql {
    return
        <<SQL,
CREATE TABLE stars (
    id           int   primary key,
    name         text,
    x            int,
    y            int,
    color        text,
    zone         text,
    last_checked datetime,
    station_id   int
)
SQL
        <<SQL,
CREATE TABLE orbitals (
    body_id        int,
    star_id        int,
    orbit          int,
    x              int,
    y              int,
    type           text,
    subtype        text,
    excavated_by   int,
    name           text,

    water          int,
    size           int,
    anthracite     int,
    bauxite        int,
    beryl          int,
    chalcopyrite   int,
    chromite       int,
    fluorite       int,
    galena         int,
    goethite       int,
    gold           int,
    gypsum         int,
    halite         int,
    kerogen        int,
    magnetite      int,
    methane        int,
    monazite       int,
    rutile         int,
    sulfur         int,
    trona          int,
    uraninite      int,
    zircon         int,

    empire_id      int,
    last_checked   datetime,
    last_scanned   datetime,
    station_id     int,
    PRIMARY KEY(star_id, orbit),
    FOREIGN KEY(star_id) REFERENCES stars(id)
)
SQL
        <<SQL,
CREATE TABLE empires (
    id int,
    name text
)
SQL
        <<SQL,
CREATE TABLE ships (
    ship_id        int,
    body_id        int,
    type           text,
    destination    int,
    constructed    datetime,
    arriving       datetime,

    PRIMARY KEY(ship_id)
)
SQL
        <<SQL,
CREATE INDEX orbital_x_y on orbitals(x,y)
SQL
        <<SQL,
CREATE INDEX zone on stars(zone)
SQL
        <<SQL,
CREATE INDEX star_y on stars(y)
SQL
        <<SQL,
CREATE INDEX empire_id on empires(id)
SQL
}

sub upgrade_star_db {
    output("Performing upgrade...");
    my @tests = (
        [
            'select zone from stars limit 1',
            [
                'alter table stars add zone text',
                'create index zone on stars(zone)',
                q{update stars set zone = cast(x/250 as text) || '|' || cast(y/250 as text) where zone is null},
            ],
        ],
        [
            'select name from orbitals limit 1',
            ['alter table orbitals add name text'],
        ],
        [
            'select empire_id from orbitals limit 1',
            ['alter table orbitals add empire_id int'],
        ],
        [
            'select last_checked from orbitals limit 1',
            ['alter table orbitals add last_checked datetime'],
        ],
        [
            'select last_checked from stars limit 1',
            ['alter table stars add last_checked datetime'],
        ],
        [
            'select water from orbitals limit 1',
            [
                'alter table orbitals add water int',
                'alter table orbitals add size int',
                map { "alter table orbitals add $_ int" } ore_types(),
            ],
        ],
        [
            'select id from empires limit 1',
            [
                'create table empires (id int, name text)',
                'create index empire_id on empires(id)',
            ],
        ],
        [
            'select subtype from orbitals limit 1',
            [
                'alter table orbitals add subtype text',
            ],
        ],
        [
            'select excavated_by from orbitals limit 1',
            [
                'alter table orbitals add excavated_by int',
            ],
        ],
        [
            'select station_id from orbitals limit 1',
            [
                'alter table orbitals add station_id int',
                'alter table stars add station_id int',
            ],
        ],
        [
            'select y from stars indexed by star_y limit 1',
            ['create index if not exists star_y on stars(y)'],
        ],
        [
            'select last_scanned from orbitals limit 1',
            [
                'alter table orbitals add last_scanned datetime',
            ],
        ],
    );

    check_and_upgrade(@$_) for @tests;
    output("done\n");
}

sub check_and_upgrade {
    my ($check, $upgrade_sql) = @_;

    # Test each new element and migrate as necessary
    my $ok = eval {
        return 0 unless defined $check;
        verbose("Running test SQL: $check\n");
        $star_db->do($check);
        return 1;
    };
    unless ($ok) {
        verbose("Test failed, performing update(s)\n");
        for (@$upgrade_sql) {
            verbose("Running update SQL: $_\n");
            $star_db->do($_);
        }
    }
}

# Bodies sit at most a couple of units from their star (2 on one axis, 1 on
# the other) and no two stars have overlapping orbits, so the closest star
# within this squared distance of a body's coordinates is unambiguous.
my $STAR_CUTOFF = 25;

sub closest_star_to {
    my ($x, $y) = @_;
    my ($id, $name, $sx, $sy) = $star_db->selectrow_array(
        # CAST(? AS NUMERIC): DBD::SQLite binds params as TEXT, which would
        # otherwise lose to numeric values in SQLite's type ordering.
        q{select id, name, x, y from stars
          where (x - ?) * (x - ?) + (y - ?) * (y - ?) <= CAST(? AS NUMERIC)
          order by (x - ?) * (x - ?) + (y - ?) * (y - ?), id asc limit 1},
        {}, $x, $x, $y, $y, $STAR_CUTOFF, $x, $x, $y, $y);
    return unless defined $sx;
    return { id => $id, name => $name, x => $sx, y => $sy };
}

sub planet_coords {
    my ($body_id) = @_;
    my $result = eval { $client->body_buildings($body_id) };
    return unless $result;
    my $body = $result->{status} && $result->{status}{body};
    return unless $body && defined $body->{x} && defined $body->{y};
    return [$body->{x}, $body->{y}];
}

# A scan mail whose target has no orbitals row is kept in the inbox until the
# system has been probed and ingested.  Close the loop proactively: send a
# probe to the system's star so the next --fetch ingest creates the row that
# lets a later run record the very scan the mail reports.
sub send_ingest_probe {
    my ($x, $y, $body_name, $sent_href) = @_;
    my $star = closest_star_to($x, $y);
    unless ($star) {
        output("no star within " . int(sqrt($STAR_CUTOFF))
             . " of ($x,$y) in the star db; cannot pick an ingest probe target\n");
        return;
    }
    return if $sent_href->{"$star->{x},$star->{y}"}++;
    my $empire = $client->empire_status;
    my %planets = map { $empire->{planets}{$_}, $_ } keys %{$empire->{planets}};
    my ($best_body, $best_ship, $best_dist);
    for my $body_id (values %planets) {
        my $ships = eval { $client->port_all_ships($body_id) };
        next unless $ships;
        for my $ship (@{$ships->{ships} || []}) {
            next unless ($ship->{type} || '') eq 'probe';
            if (($ship->{task} || '') eq 'Travelling') {
                my $to = $ship->{to} or next;
                return if ($to->{x} || 0) == $star->{x} && ($to->{y} || 0) == $star->{y};
            }
            next unless ($ship->{task} || '') eq 'Docked';
            my $coords = planet_coords($body_id);
            next unless $coords;
            my $dist = ($coords->[0] - $star->{x}) ** 2 + ($coords->[1] - $star->{y}) ** 2;
            if (!defined($best_dist) || $dist < $best_dist) {
                $best_body = $body_id;
                $best_ship = $ship;
                $best_dist = $dist;
            }
        }
    }
    unless ($best_ship) {
        output("no docked probe available to ingest $star->{name} ($star->{x},$star->{y}); probe_hunter will restock\n");
        return;
    }
    if ($opts{noaction}) {
        output("(noaction) would send a probe to $star->{name} ($star->{x},$star->{y}) from $planets{$best_body}\n");
        return;
    }
    my $result = eval { $client->send_ship($best_ship->{id}, { x => $star->{x}, y => $star->{y} }) };
    unless ($result) {
        output("couldn't send a probe to $star->{name} ($star->{x},$star->{y}): $@\n");
        return;
    }
    my $eta = Client::parse_time($result->{ship}{date_arrives});
    output("sent a probe to $star->{name} ($star->{x},$star->{y}) from $planets{$best_body}"
         . ($eta ? ", arriving " . Client::format_time($eta) : "")
         . ", so a later run records the scan of $body_name\n");
    return;
}

sub scan_mail_mode {
    my $ok = eval { $star_db->do('select last_scanned from orbitals limit 1'); 1 };
    unless ($ok) {
        die "Database is missing orbitals.last_scanned; run with --upgrade first\n";
    }

    my ($updated, $trashed, $unrecorded, $stale, $passes) = (0, 0, 0, 0, 0);
    my %probe_sent;
    while ($passes++ < 50) {
        my $inbox = $client->mail_inbox({ page_number => 1 });
        my @matches;
        for my $message (@{$inbox->{messages} || []}) {
            my @tags = @{$message->{tags} || []};
            # Live traffic tags scan mail with Attack only; the server clone's
            # templates also list Alert, but live mails do not carry it.
            next unless grep { $_ eq 'Attack' } @tags;
            next unless ($message->{subject} || '') =~ /^(?:Scanner Results|Asteroid Found)\z/;
            push @matches, $message;
        }
        last unless @matches;

        my @trash_ids;
        for my $message (@matches) {
            my $detail = $client->mail_message($message->{id});
            my $body = $detail && $detail->{message} ? $detail->{message}{body} : '';
            my ($x, $y, $name) = $body =~ /\{Starmap (-?\d+) (-?\d+) ([^}]+)\}/;
            my $when = defined($message->{date}) ? Client::parse_time($message->{date}) : undef;
            unless (defined($x) && defined($y) && $when) {
                output("message $message->{id} ('$message->{subject}') has no parseable scan target or date; leaving it in the inbox\n");
                next;
            }
            my $stamp = strftime('%Y-%m-%d %H:%M:%S', gmtime($when));
            # A scan whose target has no orbitals row cannot be recorded, and
            # the mail is the only record that the scan ever happened.  Keep it:
            # once a probe ingest creates the row, a later run records the scan
            # from this very mail.  Only recorded (or already-superseded) scans
            # are trashed, so nothing unrecorded is ever lost to the trash.
            my ($exists) = $star_db->selectrow_array(
                q{select 1 from orbitals where x = ? and y = ?}, {}, $x, $y);
            if (!$exists) {
                $unrecorded++;
                output("scan of $name ($x,$y) at $stamp has no orbitals row; leaving the mail in the inbox\n");
                send_ingest_probe($x, $y, $name, \%probe_sent);
                next;
            }
            if ($opts{noaction}) {
                output("(noaction) would record scan of $name ($x,$y) at $stamp\n");
                push @trash_ids, $message->{id};
                next;
            }
            # DBI's do() returns "0E0" (zero-but-true) when an update matches
            # no rows; numify so the stale branch is reachable.
            my $rows = ($star_db->do(
                q{update orbitals set last_scanned = ? where x = ? and y = ?
                  and (last_scanned is null or last_scanned < ?)},
                {}, $stamp, $x, $y, $stamp) || 0) + 0;
            if ($rows) {
                $updated += $rows;
            }
            else {
                $stale++;
                output("scan of $name ($x,$y) at $stamp is already covered by a newer recorded scan; trashing the stale mail\n");
            }
            push @trash_ids, $message->{id};
        }

        if ($opts{noaction}) {
            output("(noaction) would trash " . scalar(@trash_ids) . " scan mail(s)\n");
            last;
        }

        # Commit before trashing: a crash between the two leaves the mail to be
        # reprocessed (the update is idempotent), never a trashed but unrecorded scan.
        $star_db->commit;
        last unless @trash_ids;
        my $result = $client->mail_trash(\@trash_ids);
        $trashed += scalar @{$result->{success} || []};
    }
    output(($opts{noaction} ? '(noaction) ' : '')
           . "scan mail: recorded $updated, stale $stale, unrecordable $unrecorded (mails kept in inbox), trashed $trashed\n");
    return;
}

sub usage {
    diag(<<END);
Usage: $0 [options]

Update the stars.db SQLite database for use with glyphinator.pl

Options:
  --verbose              - Be more verbose
  --quiet                - Only print errors
  --config <file>        - Specify a GLC config file, normally lacuna.yml.
  --db <file>            - Specify a star database, normally stars.db.
  --create-db            - Create the star database and initialize the schema.
  --upgrade              - Update database if any schema changes are required.
  --merge-db <file>      - Copy missing data from another database file
  --no-fetch             - Don't fetch probe data, only merge databases
  --no-vacuum            - Don't vacuum the db when finished
  --planet <name>        - Specify a planet to process.  This option can be
                           passed multiple times to indicate several planets.
                           If this is not specified, all relevant colonies will
                           be inspected.
  --scan-nearby          - Scan around your planets and space stations for other
                            planets to send excavators to.
  --scan-sectors <num>   - Scan <num> sectors around each planet. Default is 1.
                            (Each sector is a 30x30 square.)
  --scan-mail            - Read scanner arrival mails ("Scanner Results" /
                            "Asteroid Found"), record each scan's time on the
                            matching orbitals row, then trash the mail. A scan
                            whose target has no orbitals row is left in the
                            inbox unrecorded and a probe is sent to the
                            system's star: the mail is the only record of that
                            scan, and a later run records it once the probe's
                            data is ingested (run --fetch after it lands).
  --noaction             - With --scan-mail: report what would be recorded and
                            trashed (and which ingest probes would be sent)
                            without writing to the database, trashing, or
                            sending.
END
    exit 1;
}

sub verbose {
    return unless $opts{v};
    print @_;
}

sub output {
    return if $opts{q};
    print @_;
}

sub diag {
    my ($msg) = @_;
    print STDERR $msg;
}
