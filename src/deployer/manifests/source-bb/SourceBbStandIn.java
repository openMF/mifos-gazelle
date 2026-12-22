import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.Executors;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Gazelle's source building block stand-in (GAZ-381): it receives the batch status push (bulk-processor's
 * X-CallbackURL callback) as a GovStack source would, and serves the last one per batch so tests can check it.
 * It replaces mock-payment-schema's callback receiver, which Gazelle stops deploying. It receives vouchers'
 * callbacks too (GAZ-400), which vouchers sends with PUT.
 *
 * POST or PUT /batches/{id}/callback   stores the body (200)
 * POST or PUT /vouchers/{id}/callback  stores the body (200)
 * GET  /batches/{id}/callback, /vouchers/{id}/callback  the last body stored (200), or 404
 * GET  /                               200 (readiness)
 *
 * Run with: java SourceBbStandIn.java (Java 21, no dependencies). In memory only, and it keeps the newest 1000.
 */
public class SourceBbStandIn {

    private static final Pattern CALLBACK = Pattern.compile("^/(batches|vouchers)/([A-Za-z0-9._-]{1,128})/callback$");
    private static final int MAX_BATCHES = 1000;
    private static final int MAX_BODY = 1_000_000;
    private static final Map<String, String> CALLBACKS = new ConcurrentHashMap<>();

    public static void main(String[] args) throws IOException {
        int port = Integer.parseInt(System.getenv().getOrDefault("PORT", "8080"));
        HttpServer server = HttpServer.create(new InetSocketAddress(port), 0);
        server.createContext("/", SourceBbStandIn::handle);
        server.setExecutor(Executors.newFixedThreadPool(4));
        server.start();
        System.out.println("source-bb stand-in listening on " + port);
    }

    private static void handle(HttpExchange exchange) throws IOException {
        try (exchange) {
            String path = exchange.getRequestURI().getPath();
            String method = exchange.getRequestMethod();
            if ("/".equals(path) && "GET".equals(method)) {
                send(exchange, 200, "ok");
                return;
            }
            Matcher m = CALLBACK.matcher(path);
            if (!m.matches()) {
                send(exchange, 404, "not found");
                return;
            }
            String id = m.group(1) + "/" + m.group(2);
            if ("POST".equals(method) || "PUT".equals(method)) {
                byte[] body = exchange.getRequestBody().readNBytes(MAX_BODY);
                if (CALLBACKS.size() >= MAX_BATCHES && !CALLBACKS.containsKey(id)) {
                    CALLBACKS.clear();
                }
                CALLBACKS.put(id, new String(body, StandardCharsets.UTF_8));
                System.out.println("Callback received for " + id);
                send(exchange, 200, "received");
            } else if ("GET".equals(method)) {
                String stored = CALLBACKS.get(id);
                if (stored == null) {
                    send(exchange, 404, "no callback for " + id);
                } else {
                    exchange.getResponseHeaders().set("Content-Type", "application/json");
                    send(exchange, 200, stored);
                }
            } else {
                send(exchange, 405, "method not allowed");
            }
        }
    }

    private static void send(HttpExchange exchange, int status, String body) throws IOException {
        byte[] bytes = body.getBytes(StandardCharsets.UTF_8);
        exchange.sendResponseHeaders(status, bytes.length);
        try (OutputStream out = exchange.getResponseBody()) {
            out.write(bytes);
        }
    }
}
