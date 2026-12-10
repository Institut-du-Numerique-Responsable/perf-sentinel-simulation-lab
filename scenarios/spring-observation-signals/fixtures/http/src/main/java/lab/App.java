package lab;

import java.io.IOException;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.util.List;

import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletException;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;

import org.springframework.boot.SpringApplication;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.boot.context.event.ApplicationReadyEvent;
import org.springframework.boot.web.server.context.WebServerApplicationContext;
import org.springframework.context.annotation.Bean;
import org.springframework.context.event.EventListener;
import org.springframework.data.jpa.repository.JpaRepository;
import org.springframework.data.jpa.repository.config.EnableJpaRepositories;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RestController;
import org.springframework.web.client.RestClient;
import org.springframework.web.filter.OncePerRequestFilter;

/**
 * One inbound request, GET /batch, sent through the unobserved JDK client so
 * it is the trace root. /batch runs, in order, through the auto-configured
 * observed RestClient:
 *   1. 6 GET /api/users/{name}/access, non-numeric template variable
 *   2. 3 GET /api/items/{id}, numeric ids
 *   3. 2 GET built from a URI, no template (Micrometer uri=none)
 *   4. 1 GET to an unmapped path (meant for server uri NOT_FOUND, Boot 4.1
 *      tags it /** instead) and 1 to /legacy, answered 302 by a filter
 *      before any handler (server uri REDIRECTION)
 *   5. 16 sequential GET /api/slow/{id}, 50 ms each
 * then a Hibernate lazy-load N+1: 6 authors, each author's books touched.
 * lab.warmup (default true) first sends GET /warmup, its own trace, which runs
 * that loop once with tracing on, so the loop in /batch runs warm. A warm-up
 * with observations off left the first traced query about 3x slower.
 * The app then exits, which flushes the exporter.
 */
@SpringBootApplication
@EnableJpaRepositories(considerNestedRepositories = true)
@RestController
public class App {

    private static final List<String> NAMES = List.of("alice", "bob", "carol", "dave", "erin", "frank");

    private final Work work;
    private final RestClient.Builder builder;
    private final WebServerApplicationContext ctx;
    private final boolean warmup;

    App(Work work, RestClient.Builder builder, WebServerApplicationContext ctx,
            @Value("${lab.warmup:true}") boolean warmup) {
        this.work = work;
        this.builder = builder;
        this.ctx = ctx;
        this.warmup = warmup;
    }

    public static void main(String[] args) {
        SpringApplication.run(App.class, args);
    }

    @GetMapping("/api/users/{name}/access")
    String access(@PathVariable String name) {
        return "granted";
    }

    @GetMapping("/api/items/{id}")
    String item(@PathVariable int id) {
        return "item";
    }

    @GetMapping("/api/slow/{id}")
    String slow(@PathVariable int id) throws InterruptedException {
        Thread.sleep(50);
        return "slow";
    }

    /** Answers /legacy with a 302 before any handler mapping runs, so the server span has no route. */
    @Bean
    OncePerRequestFilter legacyRedirect() {
        return new OncePerRequestFilter() {
            @Override
            protected void doFilterInternal(HttpServletRequest req, HttpServletResponse res, FilterChain chain)
                    throws ServletException, IOException {
                if ("/legacy".equals(req.getRequestURI())) {
                    res.sendRedirect("/api/items/1");
                    return;
                }
                chain.doFilter(req, res);
            }
        };
    }

    @GetMapping("/warmup")
    String warmup() {
        work.lazyLoads();
        return "warm";
    }

    @GetMapping("/batch")
    String batch() {
        String base = "http://localhost:" + ctx.getWebServer().getPort();
        RestClient client = builder.clone().baseUrl(base).build();
        for (String name : NAMES) {
            client.get().uri("/api/users/{name}/access", name).retrieve().toBodilessEntity();
        }
        for (int id = 1; id <= 3; id++) {
            client.get().uri("/api/items/{id}", id).retrieve().toBodilessEntity();
        }
        for (int i = 0; i < 2; i++) {
            client.get().uri(URI.create(base + "/api/users/zoe/access")).retrieve().toBodilessEntity();
        }
        client.get().uri("/api/nowhere").retrieve().onStatus(s -> true, (req, res) -> { }).toBodilessEntity();
        client.get().uri("/legacy").retrieve().onStatus(s -> true, (req, res) -> { }).toBodilessEntity();
        for (int i = 1; i <= 16; i++) {
            client.get().uri("/api/slow/{id}", i).retrieve().toBodilessEntity();
        }
        work.lazyLoads();
        return "done";
    }

    @EventListener(ApplicationReadyEvent.class)
    void drive(ApplicationReadyEvent event) throws Exception {
        // Unobserved JDK client, so each trace root is the inbound SERVER span.
        HttpClient http = HttpClient.newHttpClient();
        String base = "http://localhost:" + ctx.getWebServer().getPort();
        if (warmup) {
            http.send(HttpRequest.newBuilder(URI.create(base + "/warmup")).build(), HttpResponse.BodyHandlers.ofString());
        }
        http.send(HttpRequest.newBuilder(URI.create(base + "/batch")).build(), HttpResponse.BodyHandlers.ofString());
        System.exit(SpringApplication.exit(event.getApplicationContext(), () -> 0));
    }

    @Service
    static class Work {
        private final AuthorRepo authors;

        Work(AuthorRepo authors) {
            this.authors = authors;
        }

        @Transactional(readOnly = true)
        public void lazyLoads() {
            for (Author a : authors.findAll()) {
                a.books.size();
            }
        }
    }

    interface AuthorRepo extends JpaRepository<Author, Integer> { }
}
