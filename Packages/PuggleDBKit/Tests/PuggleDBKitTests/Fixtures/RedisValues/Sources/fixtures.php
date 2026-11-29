<?php
// Writes PuggleDB's PHP serialize fixtures. Run by make-fixtures.sh inside php:8.4-cli-alpine; the output folder is
// the argument.
error_reporting(E_ALL & ~E_DEPRECATED);
$out = $argv[1] . "/PHP";
@mkdir($out, 0777, true);

function put($name, $data) {
    global $out;
    file_put_contents("$out/$name", $data);
}

class Pug {
    public $name = "Biscuit";
    protected $age = 3;
    private $secret = "naps";
}

enum Suit: string {
    case Hearts = 'H';
    case Spades = 'S';
}

class Legacy implements Serializable {
    public function serialize() { return "pug:3"; }
    public function unserialize($data) {}
}

put("null.txt", serialize(null));
put("scalars.txt", serialize([null, true, false, 0, -7, 42, PHP_INT_MAX, PHP_INT_MIN, 0.1, 1.0, -0.0, 1e100, 1.5e-7, INF, -INF, NAN, "",
                              "héllo ☕", "bin\x00\xff"]));
put("list.txt", serialize(["ball", "rope"]));
put("assoc.txt", serialize(["name" => "Biscuit", "age" => 3, "toys" => ["ball", "rope"], 5 => "five", "-3" => "minus three", "007" => "bond"]));
put("object.txt", serialize(new Pug()));
put("std.txt", serialize((object)["a" => 1, "b" => [true]]));
put("enum.txt", serialize(Suit::Hearts));
put("legacy.txt", serialize(new Legacy()));
put("nested.txt", serialize(["a" => ["b" => ["c" => []]]]));
$shared = new stdClass();
$shared->n = 1;
put("object-references.txt", serialize([$shared, $shared]));
$value = [1];
$references = [&$value, &$value];
put("references.txt", serialize($references));

// Floats as PHP writes them: each line is the double's bits in hex, a space, and serialize()'s output.
$floats = [0.1, 1.0, 1.5, 100.0, 1e14, 1e15, 1e16, 1e17, 1e21, 1e22, 123456789012345678.0, 0.001, 0.0001, 0.00001, 1.5e-7, 5e-324,
           PHP_FLOAT_MAX, PHP_FLOAT_MIN, -2.5, M_PI, M_E, 1 / 3, 2 / 3, 0.1 + 0.2, 9007199254740993.0, -0.0, 0.0, 12345.678, 1e-10];
mt_srand(20261128);
while (count($floats) < 3000) {
    $bytes = "";
    for ($i = 0; $i < 8; $i++) { $bytes .= chr(mt_rand(0, 255)); }
    $double = unpack("E", $bytes)[1];
    if (is_finite($double)) { $floats[] = $double; }
}
for ($i = 0; $i < 1000; $i++) { $floats[] = mt_rand(0, 1000000) / 1000; }
$lines = "";
foreach ($floats as $double) { $lines .= bin2hex(pack("E", $double)) . " " . serialize($double) . "\n"; }
put("floats.txt", $lines);

// JSON decoded into arrays and serialized: each line is the JSON in base64, a tab, and serialize()'s output.
$texts = ['{"a":1,"b":[1,2,{"c":null}]}', '[]', '{}', '{"0":"zero","1":"one"}', '{"5":"x","-3":"y","007":"z","-0":"w"}',
          '[1.0,0.5,1e25,-0.0,1.5e-7,100.0]', '{"name":"Biscuit","weight":8.25,"good":true}', '"héllo ☕"', '[[],[[]],{"k":{}}]'];
$lines = "";
foreach ($texts as $text) { $lines .= base64_encode($text) . "\t" . serialize(json_decode($text, true)) . "\n"; }
put("json.txt", $lines);
put("gzcompress.zlib", gzcompress(str_repeat("Biscuit the pug naps. ", 20)));
