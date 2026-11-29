// Writes PuggleDB's Java serialization fixtures. Run by make-fixtures.sh inside eclipse-temurin:21-jdk-alpine; the
// output folder is the argument.
import java.io.*;
import java.math.BigDecimal;
import java.math.BigInteger;
import java.sql.Timestamp;
import java.time.*;
import java.util.*;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CopyOnWriteArrayList;

public class Fixtures {
    enum Color { RED, GREEN }

    static class Animal implements Serializable {
        private static final long serialVersionUID = 1L;
        String species = "dog";
    }

    static class Address implements Serializable {
        private static final long serialVersionUID = 1L;
        String city = "Montréal";
        int zip = 12345;
    }

    static class Person extends Animal {
        private static final long serialVersionUID = 2L;
        String name = "Biscuit";
        int age = 3;
        double score = 9.5;
        boolean active = true;
        char initial = 'B';
        long id = 1234567890123L;
        short level = -2;
        byte flags = 7;
        float ratio = 0.25f;
        Address address = new Address();
        String[] tags = {"pug", "nap"};
        int[] numbers = {1, 2, 3};
        byte[] avatar = {1, 2, (byte) 0xFF};
        List<String> nicknames = new ArrayList<>(List.of("Bis", "Cuit"));
        Map<String, Integer> scores = new LinkedHashMap<>();
        Color favorite = Color.GREEN;
        Date born = new Date(1700000000123L);
        transient String secret = "hidden";

        Person() {
            scores.put("fetch", 10);
            scores.put("nap", 99);
        }
    }

    static class Node implements Serializable {
        private static final long serialVersionUID = 1L;
        String name;
        Node next;

        Node(String name) { this.name = name; }
    }

    public static class Point implements Externalizable {
        private static final long serialVersionUID = 1L;
        int x = 3;
        int y = 4;

        public Point() {}

        public void writeExternal(ObjectOutput out) throws IOException {
            out.writeInt(x);
            out.writeInt(y);
        }

        public void readExternal(ObjectInput in) throws IOException {
            x = in.readInt();
            y = in.readInt();
        }
    }

    static class Custom implements Serializable {
        private static final long serialVersionUID = 1L;
        int count = 2;

        private void writeObject(ObjectOutputStream out) throws IOException {
            out.defaultWriteObject();
            out.writeInt(42);
            out.writeObject("extra");
        }
    }

    static void write(String directory, String name, Object... objects) throws IOException {
        try (ObjectOutputStream out = new ObjectOutputStream(new FileOutputStream(new File(directory, name)))) {
            for (Object object : objects) out.writeObject(object);
        }
    }

    public static void main(String[] arguments) throws Exception {
        String directory = arguments[0] + "/Java";
        new File(directory).mkdirs();
        write(directory, "person.ser", new Person());
        write(directory, "string.ser", "Hello, Java");
        write(directory, "unicode.ser", "nul\u0000 and 🐶 café");
        write(directory, "numbers.ser", new ArrayList<Object>(List.of(42, -7L, 2.5, 1.5f, (short) 3, (byte) -1, true, 'z',
                new BigInteger("123456789012345678901234567890"), new BigInteger("-98765432109876543210"), new BigDecimal("12345.6789"),
                new BigDecimal("-0.0001"), BigInteger.ZERO)));

        Map<String, Object> collections = new LinkedHashMap<>();
        collections.put("arrayList", new ArrayList<Object>(List.of(1, "two")));
        collections.put("linkedList", new LinkedList<>(List.of("a", "b")));
        collections.put("hashSet", new HashSet<>(List.of(1, 2, 3)));
        collections.put("linkedHashSet", new LinkedHashSet<>(List.of("z", "a")));
        collections.put("treeSet", new TreeSet<>(List.of("b", "a")));
        collections.put("treeMap", new TreeMap<>(Map.of("b", 2, "a", 1)));
        collections.put("hashMap", new HashMap<>(Map.of("k", "v")));
        collections.put("hashtable", new Hashtable<>(Map.of("t", 1)));
        collections.put("arrayDeque", new ArrayDeque<>(List.of(1, 2)));
        collections.put("vector", new Vector<>(List.of("v")));
        collections.put("unmodifiable", Collections.unmodifiableList(new ArrayList<>(List.of("u"))));
        collections.put("singleton", Collections.singletonList("s"));
        collections.put("emptyMap", Collections.emptyMap());
        collections.put("asList", Arrays.asList("p", "q"));
        collections.put("listOf", List.of(1, 2));
        collections.put("mapOf", Map.of("m", 1));
        EnumMap<Color, Integer> enumMap = new EnumMap<>(Color.class);
        enumMap.put(Color.RED, 1);
        collections.put("enumMap", enumMap);
        Properties properties = new Properties();
        properties.setProperty("key", "value");
        collections.put("properties", properties);
        collections.put("concurrent", new ConcurrentHashMap<>(Map.of("c", 1)));
        collections.put("priorityQueue", new PriorityQueue<>(List.of(3, 1, 2)));
        collections.put("copyOnWrite", new CopyOnWriteArrayList<>(List.of("w")));
        write(directory, "collections.ser", collections);

        Timestamp timestamp = new Timestamp(1700000000123L);
        timestamp.setNanos(123456789);
        List<Object> dates = new ArrayList<>(List.of(new Date(1700000000123L), timestamp, Instant.ofEpochSecond(1700000000, 123000000),
                LocalDate.of(2026, 11, 28), LocalTime.of(16, 5, 9, 250000000), LocalTime.of(10, 15), LocalDateTime.of(2026, 11, 28, 16, 5, 9),
                ZonedDateTime.of(LocalDateTime.of(2026, 11, 28, 16, 5), ZoneId.of("Europe/Paris")),
                OffsetDateTime.of(2026, 11, 28, 16, 5, 9, 0, ZoneOffset.ofHours(-5)), Duration.ofSeconds(29172, 345000000),
                Duration.ofMillis(-500), Period.of(1, 2, 3), Year.of(2026), YearMonth.of(2026, 11), MonthDay.of(11, 28),
                ZoneOffset.ofHoursMinutes(5, 30), UUID.fromString("123e4567-e89b-12d3-a456-426614174000")));
        write(directory, "dates.ser", dates);

        Node first = new Node("a");
        Node second = new Node("b");
        first.next = second;
        second.next = first;
        write(directory, "cycle.ser", first);
        write(directory, "externalizable.ser", new Point());
        write(directory, "custom.ser", new Custom());
        write(directory, "enum.ser", Color.RED);
        write(directory, "array.ser", (Object) new String[][] {{"a", "b"}, {"c"}});
        write(directory, "two-objects.ser", "first", 2);
        List<String> shared = new ArrayList<>(List.of("x"));
        write(directory, "shared.ser", new ArrayList<Object>(List.of(shared, shared)));
        try (ObjectOutputStream out = new ObjectOutputStream(new FileOutputStream(new File(directory, "block-data.ser")))) {
            out.writeInt(7);
            out.writeObject("after");
        }
    }
}
