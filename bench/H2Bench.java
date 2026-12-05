import java.io.*;
import java.math.*;
import java.nio.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.security.*;
import java.sql.*;
import java.time.LocalDate;
import java.util.*;
import org.h2.util.ScriptReader;

/** Embedded JDBC peer, deliberately not a native-C engine comparison. */
class H2Bench {
    static String text(DataInputStream input) throws IOException {
        int length = input.readInt();
        if (length < 0 || length > 1048576) throw new IOException("invalid input cell size");
        byte[] bytes = input.readNBytes(length);
        if (bytes.length != length) throw new EOFException();
        return new String(bytes, StandardCharsets.UTF_8);
    }
    static List<String> split(String sql) {
        List<String> result = new ArrayList<>();
        try (ScriptReader reader = new ScriptReader(new StringReader(sql))) {
            for (String part; (part = reader.readStatement()) != null;) {
                if (!part.isBlank()) result.add(part);
            }
        }
        return result;
    }
    static void load(Connection connection, Path input) throws Exception {
        connection.setAutoCommit(false);
        try (DataInputStream stream = new DataInputStream(new BufferedInputStream(Files.newInputStream(input)))) {
            int tables = stream.readInt();
            for (int table = 0; table < tables; table++) {
                String name = text(stream);
                int columns = stream.readInt();
                String[] kinds = new String[columns];
                for (int i = 0; i < columns; i++) kinds[i] = text(stream);
                long rows = stream.readLong();
                String sql = "INSERT INTO " + name + " VALUES(" + String.join(",", Collections.nCopies(columns, "?")) + ")";
                try (PreparedStatement statement = connection.prepareStatement(sql)) {
                    for (long row = 0; row < rows; row++) {
                        for (int i = 0; i < columns; i++) {
                            if (!stream.readBoolean()) { statement.setObject(i + 1, null); continue; }
                            switch (kinds[i]) {
                            case "BIGINT": statement.setLong(i + 1, stream.readLong()); break;
                            case "DECIMAL(18,2)": statement.setBigDecimal(i + 1, BigDecimal.valueOf(stream.readLong(), 2)); break;
                            case "DATE": statement.setObject(i + 1, LocalDate.ofEpochDay(stream.readLong())); break;
                            case "TEXT": statement.setString(i + 1, text(stream)); break;
                            case "BLOB": {
                                int length = stream.readInt();
                                if (length < 0 || length > 1048576) throw new IOException("invalid blob size");
                                byte[] bytes = stream.readNBytes(length);
                                if (bytes.length != length) throw new EOFException();
                                statement.setBytes(i + 1, bytes); break;
                            }
                            default: throw new IOException("unknown dataset type");
                            }
                        }
                        statement.addBatch();
                        if ((row + 1) % 512 == 0) statement.executeBatch();
                    }
                    if (rows % 512 != 0) statement.executeBatch();
                }
            }
            if (stream.read() != -1) throw new IOException("trailing dataset bytes");
            connection.commit();
        } catch (Exception failure) {
            connection.rollback();
            throw failure;
        } finally { connection.setAutoCommit(true); }
    }
    static void number(MessageDigest hash, long value) {
        for (int i = 0; i < 8; i++) { hash.update((byte) value); value >>= 8; }
    }
    static void bytes(MessageDigest hash, byte tag, byte[] bytes) {
        hash.update(tag); number(hash, bytes.length); hash.update(bytes);
    }
    static void cell(MessageDigest hash, Object value) throws Exception {
        if (value == null) { hash.update((byte)'N'); return; }
        if (value instanceof String) bytes(hash, (byte)'T', ((String)value).getBytes(StandardCharsets.UTF_8));
        else if (value instanceof byte[]) bytes(hash, (byte)'B', (byte[]) value);
        else if (value instanceof Blob) { Blob blob = (Blob)value; bytes(hash, (byte)'B', blob.getBytes(1, Math.toIntExact(blob.length()))); blob.free(); }
        else if (value instanceof Clob) { Clob clob = (Clob)value; bytes(hash, (byte)'T', clob.getSubString(1, Math.toIntExact(clob.length())).getBytes(StandardCharsets.UTF_8)); clob.free(); }
        else if (value instanceof Double || value instanceof Float) { hash.update((byte)'F'); number(hash, Double.doubleToRawLongBits(((Number)value).doubleValue())); }
        else {
            long integer;
            if (value instanceof BigDecimal) {
                BigDecimal decimal = (BigDecimal)value;
                integer = decimal.scale() == 0 ? decimal.longValueExact() : decimal.movePointRight(2).longValueExact();
            } else if (value instanceof BigInteger) integer = ((BigInteger)value).longValueExact();
            else if (value instanceof Number) integer = ((Number)value).longValue();
            else if (value instanceof java.sql.Date) integer = ((java.sql.Date)value).toLocalDate().toEpochDay();
            else if (value instanceof Boolean) integer = (Boolean)value ? 1 : 0;
            else throw new SQLException("unsupported result type " + value.getClass());
            hash.update((byte)'I'); number(hash, integer);
        }
    }
    record Result(long rows, String checksum) {}
    static Result execute(Connection connection, List<String> sql, boolean hashing) throws Exception {
        MessageDigest hash = hashing ? MessageDigest.getInstance("SHA-256") : null;
        if (hash != null) hash.update("goossql-native-result-v1\0".getBytes(StandardCharsets.UTF_8));
        long rows = 0;
        for (String command : sql) {
            try (PreparedStatement statement = connection.prepareStatement(command)) {
                boolean query = statement.execute();
                if (query) {
                    try (ResultSet result = statement.getResultSet()) {
                        int columns = result.getMetaData().getColumnCount();
                        if (hash != null) { hash.update((byte)'S'); number(hash, columns); }
                        while (result.next()) {
                            rows++;
                            if (hash != null) hash.update((byte)'R');
                            for (int i = 1; i <= columns; i++) {
                                Object value = result.getObject(i);
                                if (hash != null) cell(hash, value);
                            }
                        }
                    }
                } else if (hash != null) { hash.update((byte)'S'); number(hash, 0); }
            }
        }
        return new Result(rows, hash == null ? null : HexFormat.of().formatHex(hash.digest()));
    }
    static Result fixture(Connection connection, List<String> setup, List<String> sql, List<String> teardown) throws Exception {
        execute(connection, setup, false);
        Result result = execute(connection, sql, true);
        execute(connection, teardown, false);
        return result;
    }
    static String quote(String value) {
        if (value == null) return "null";
        StringBuilder result = new StringBuilder("\"");
        for (char ch : value.toCharArray()) {
            switch (ch) {
            case '"': result.append("\\\""); break;
            case '\\': result.append("\\\\"); break;
            case '\n': result.append("\\n"); break;
            case '\r': result.append("\\r"); break;
            case '\t': result.append("\\t"); break;
            default: if (ch < 32) result.append(String.format("\\u%04x", (int)ch)); else result.append(ch);
            }
        }
        return result.append('"').toString();
    }
    static void run(String[] args) throws Exception {
        // url, schema, typed input, workload, output, repetitions, mode
        if (args.length != 7) throw new IllegalArgumentException("url schema input workload output repetitions mode");
        String line = Files.readString(Path.of(args[3]));
        if (line.endsWith("\n")) line = line.substring(0, line.length() - 1);
        if (line.endsWith("\r")) line = line.substring(0, line.length() - 1);
        String[] fields = line.split("\t", -1);
        if (fields.length != 4) throw new IOException("workload requires four TSV fields");
        if (fields[2].startsWith("@")) throw new SQLException("JDBC peer cannot impersonate native operation/embedding API");
        List<String> setup = split(fields[1]), sql = split(fields[2]), teardown = split(fields[3]);
        int repetitions = Integer.parseInt(args[5]);
        if (repetitions < 1) throw new IllegalArgumentException("repetitions must be positive");
        try (Connection connection = DriverManager.getConnection(args[0], "sa", "")) {
            execute(connection, split(Files.readString(Path.of(args[1]))), false);
            load(connection, Path.of(args[2]));
            TreeMap<String,String> options = new TreeMap<>();
            try (Statement statement = connection.createStatement(); ResultSet result = statement.executeQuery("SELECT SETTING_NAME,SETTING_VALUE FROM INFORMATION_SCHEMA.SETTINGS ORDER BY SETTING_NAME")) {
                while (result.next()) options.put(result.getString(1), result.getString(2));
            }
            List<Long> calibration = new ArrayList<>(), samples = new ArrayList<>();
            List<String> shortQuery = List.of("SELECT 1");
            for (int i = 0; i < repetitions; i++) {
                long start = System.nanoTime();
                for (int j = 0; j < 1000; j++) execute(connection, shortQuery, false);
                calibration.add(System.nanoTime() - start);
            }
            Result expected = fixture(connection, setup, sql, teardown);
            StringJoiner verification = new StringJoiner(",", "[", "]");
            for (int i = 0; i < repetitions; i++) {
                execute(connection, setup, false);
                long start = System.nanoTime();
                Result timed = execute(connection, sql, false);
                samples.add(System.nanoTime() - start);
                execute(connection, teardown, false);
                Result verified = fixture(connection, setup, sql, teardown);
                if (!verified.equals(expected) || timed.rows != verified.rows) {
                    throw new SQLException("timed drain or independently replayed result changed across repetitions");
                }
                verification.add("{\"rows\":" + verified.rows + ",\"timed_rows\":" + timed.rows
                        + ",\"checksum\":" + quote(verified.checksum) + "}");
            }
            StringBuilder settings = new StringBuilder("{");
            for (Map.Entry<String,String> entry : options.entrySet()) {
                if (settings.length() > 1) settings.append(',');
                settings.append(quote(entry.getKey())).append(':').append(quote(entry.getValue()));
            }
            settings.append('}');
            String output = "{\"name\":" + quote(fields[0]) + ",\"backend\":\"h2\",\"mode\":" + quote(args[6])
                    + ",\"status\":\"ok\",\"rawsamples_ns\":" + samples + ",\"repetitions_requested\":" + repetitions
                    + ",\"verification_samples\":" + verification + ",\"rows\":" + expected.rows + ",\"checksum\":" + quote(expected.checksum)
                    + ",\"runtime_options\":" + settings + ",\"jdbc_url\":" + quote(args[0])
                    + ",\"java_version\":" + quote(System.getProperty("java.runtime.version"))
                    + ",\"frontend\":\"embedded JDBC prepare/execute/getObject; includes JVM/JIT/GC, not native C performance\""
                    + ",\"wrapper_calibration\":{\"case\":\"1000 prepare/execute/drain SELECT 1; includes engine work; no subtraction\",\"rawsamples_ns\":" + calibration + "}"
                    + ",\"cache_state\":{\"engine\":\"warm after untimed validation\",\"os\":\"uncontrolled; preload warms OS; not cold\"}"
                    + ",\"durability\":" + quote(args[6].equals("memory") ? "non-durable memory" : "embedded MVStore WRITE_DELAY=0; distinct H2 contract; not hardware-qualified")
                    + ",\"metrics\":{\"engine_live_bytes\":null,\"retained_bytes\":null,\"sync_count\":null,\"write_amplification\":null}"
                    + ",\"unavailable_metrics\":\"engine allocator peak, retained capacity, sync count and physical write amplification not instrumented by JDBC\"}\n";
            Files.writeString(Path.of(args[4]), output, StandardOpenOption.CREATE_NEW);
        }
    }
    public static void main(String[] args) throws Exception { run(args); }
}
