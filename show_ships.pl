#!/usr/bin/perl
use strict;
use warnings;

use FindBin;
BEGIN {
  @INC = (@INC, $FindBin::RealBin, "$FindBin::RealBin/local/lib/perl5");
}

use Client;
use File::Basename qw(dirname);
use File::Spec;
use Getopt::Long;
use JSON::XS ();
use List::Util qw(max);

autoflush STDOUT 1;
autoflush STDERR 1;

my $config_name = "config.json";
my @body_names;
my $help = 0;

our %trade_types = Client::trade_ship_types();
if (!%trade_types) {
  %trade_types = map { $_ => 1 } qw(
    barge cargo_ship dory freighter galleon
    hulk hulk_fast hulk_huge smuggler_ship spy_pod
  );
}

sub usage {
  print <<"END";
Usage: $0 [options]
  --config         Client config file (default config.json)
  --body   / -b    Colony name or id (repeatable; default all colonies)
  --help           Show this help

Cache-only inventory of every ship in the empire, grouped by home planet.
No RPC calls are made; ship data comes from cached view_all_ships snapshots.
END
}

sub read_json_file {
  my $path = shift;
  return unless defined $path && -f $path;
  open(my $fh, '<', $path) or return;
  local $/;
  my $blob = <$fh>;
  close $fh;
  return unless defined $blob && length $blob;
  return eval { JSON::XS->new->decode($blob) };
}

sub fmt_time {
  my $stamp = shift;
  return '-' unless $stamp;
  my $time = Client::parse_time($stamp);
  return '-' unless $time;
  return Client::format_time($time);
}

sub ship_eta {
  my $ship = shift;
  my $task = $ship->{task} || '';
  return fmt_time($ship->{date_arrives})   if $task eq 'Travelling';
  return fmt_time($ship->{date_available}) if $task eq 'Building';
  return '-';
}

sub ship_return {
  my $ship = shift;
  return '-' unless $trade_types{$ship->{type} || ''};
  return '-' unless ($ship->{task} || '') eq 'Travelling';
  my $arrives  = Client::parse_time($ship->{date_arrives}   || '');
  my $available= Client::parse_time($ship->{date_available} || '');
  return '-' unless $arrives && $available && $available > $arrives;
  return Client::format_time($available);
}

sub payload_items {
  my $ship = shift;
  my @items;
  for my $item (@{$ship->{payload} || []}) {
    next unless defined $item;
    (my $trimmed = $item) =~ s/^\s+//;
    $trimmed =~ s/\s+$//;
    push @items, $trimmed if length $trimmed;
  }
  return @items;
}

sub task_label {
  my $ship = shift;
  my $task = lc($ship->{task} || 'unknown');
  if ($task eq 'travelling' && payload_items($ship)) {
    $task .= ' (with cargo)';
  }
  return $task;
}

sub render_ship_rows {
  my ($ships) = @_;
  my @sorted = sort {
    lc($a->{name} // '') cmp lc($b->{name} // '')
    || ($a->{id} || 0) <=> ($b->{id} || 0)
  } @{$ships || []};
  my @rows;
  for my $ship (@sorted) {
    my @row = (
      (defined $ship->{name} && length $ship->{name}) ? $ship->{name} : '-',
      $ship->{type_human} || $ship->{type} || '-',
      defined $ship->{speed}     ? $ship->{speed}     : '-',
      defined $ship->{hold_size} ? $ship->{hold_size} : '-',
      task_label($ship),
      ship_eta($ship),
      ship_return($ship),
    );
    push @rows, { row => \@row, cargo => [payload_items($ship)] };
  }
  return @rows unless @rows;
  my @header = qw(NAME TYPE SPEED SIZE TASK ETA RETURN);
  my ($name_w, $type_w, $speed_w, $size_w, $task_w, $eta_w, $return_w) =
    map { length $_ } @header;
  for my $r (@rows) {
    my @c = @{$r->{row}};
    $name_w   = max($name_w,   length("$c[0]"));
    $type_w   = max($type_w,   length("$c[1]"));
    $speed_w  = max($speed_w,  length("$c[2]"));
    $size_w   = max($size_w,   length("$c[3]"));
    $task_w   = max($task_w,   length("$c[4]"));
    $eta_w    = max($eta_w,    length("$c[5]"));
    $return_w = max($return_w, length("$c[6]"));
  }
  my @lines;
  push @lines, sprintf("  %-*s %-*s %*s %*s %-*s %-*s %-*s",
                       $name_w, $header[0], $type_w, $header[1],
                       $speed_w, $header[2], $size_w, $header[3],
                       $task_w, $header[4], $eta_w, $header[5],
                       $return_w, $header[6]);
  for my $r (@rows) {
    my @c = @{$r->{row}};
    push @lines, sprintf("  %-*s %-*s %*s %*s %-*s %-*s %-*s",
                         $name_w, $c[0], $type_w, $c[1],
                         $speed_w, $c[2], $size_w, $c[3],
                         $task_w, $c[4], $eta_w, $c[5], $return_w, $c[6]);
    push @lines, "    " . join(", ", @{$r->{cargo}}) if @{$r->{cargo}};
  }
  return @lines;
}

sub render_planet {
  my ($name, $snapshot, $cache_present) = @_;
  my @lines;
  my $freshness = '';
  if ($snapshot && defined $snapshot->{_time}) {
    $freshness = " (as of " . Client::format_time($snapshot->{_time}) . ")";
  }
  push @lines, "$name:" . $freshness;
  unless ($cache_present) {
    push @lines, "  (no cached ship data)";
    return @lines;
  }
  my @ships = @{$snapshot->{ships} || []};
  unless (@ships) {
    push @lines, "  (no ships)";
    return @lines;
  }
  my @rows = render_ship_rows(\@ships);
  my $ship_count = scalar @ships;
  push @lines, @rows;
  my $ship_word = $ship_count == 1 ? 'ship' : 'ships';
  push @lines, "  $ship_count $ship_word";
  return @lines;
}

sub parse_args {
  GetOptions(
    "config=s" => \$config_name,
    "body|b=s" => \@body_names,
    "help"     => \$help,
  ) or die "Try '$0 --help' for usage.\n";
  usage() and exit 0 if $help;
  return;
}

sub run {
  parse_args();
  my $client = Client->new(config => $config_name);
  my $empire_path = $client->_cache_path('empire_status');
  my $empire = read_json_file($empire_path) || {};
  my %planets = %{$empire->{planets} || {}};
  my %id_by_name = reverse %planets;

  my @body_ids;
  if (@body_names) {
    for my $name (@body_names) {
      push @body_ids, ($id_by_name{$name} || $name);
    }
  }
  elsif (%planets) {
    @body_ids = keys %planets;
  }
  else {
    my $probe = $client->_cache_path('spaceport_view_all_ships', 0);
    my $body_dir = dirname(dirname($probe));
    if (-d $body_dir) {
      opendir(my $dh, $body_dir);
      while (my $entry = readdir($dh)) {
        next if $entry =~ /^\./;
        my $full = File::Spec->catfile($body_dir, $entry);
        next unless -d $full;
        next unless -f File::Spec->catfile($full, 'view_all_ships');
        push @body_ids, $entry;
      }
      closedir $dh;
    }
  }

  unless (@body_ids) {
    print "no cached empire or ship data\n";
    return;
  }

  my $total_ships = 0;
  my @planet_lines;
  for my $body_id (sort {
      (($planets{$a} || body_name_fallback($client, $a)) || "$a")
      cmp (($planets{$b} || body_name_fallback($client, $b)) || "$b")
      || "$a" cmp "$b"
  } @body_ids) {
    my $name = $planets{$body_id} || body_name_fallback($client, $body_id) || "$body_id";
    my $snapshot_path = $client->_cache_path('spaceport_view_all_ships', $body_id);
    my $snapshot = read_json_file($snapshot_path);
    my $cache_present = defined $snapshot;
    $total_ships += scalar @{$snapshot->{ships} || []} if $snapshot;
    push @planet_lines, render_planet($name, $snapshot, $cache_present);
  }

  print join("\n", @planet_lines), "\n\n";
  my $planet_count = scalar @body_ids;
  my $ship_word  = $total_ships == 1 ? 'ship' : 'ships';
  my $planet_word = $planet_count == 1 ? 'planet' : 'planets';
  print "$total_ships $ship_word on $planet_count $planet_word; cached snapshot only, no live refresh.\n";
  return;
}

sub body_name_fallback {
  my ($client, $body_id) = @_;
  my $status = read_json_file($client->_cache_path('body_status', $body_id));
  return $status->{name} if $status && $status->{name};
  return;
}

run() unless caller;

1;
