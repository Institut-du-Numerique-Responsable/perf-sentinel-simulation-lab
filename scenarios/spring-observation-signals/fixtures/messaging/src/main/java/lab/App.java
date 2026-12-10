package lab;

import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

import org.springframework.amqp.core.Binding;
import org.springframework.amqp.core.BindingBuilder;
import org.springframework.amqp.core.DirectExchange;
import org.springframework.amqp.core.Queue;
import org.springframework.amqp.rabbit.annotation.RabbitListener;
import org.springframework.amqp.rabbit.core.RabbitTemplate;
import org.springframework.beans.factory.annotation.Qualifier;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.artemis.autoconfigure.ArtemisConfigurationCustomizer;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.boot.context.event.ApplicationReadyEvent;
import org.springframework.boot.web.server.context.WebServerApplicationContext;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.context.event.EventListener;
import org.springframework.integration.annotation.ServiceActivator;
import org.springframework.integration.channel.DirectChannel;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jms.annotation.JmsListener;
import org.springframework.jms.core.JmsTemplate;
import org.springframework.messaging.MessageChannel;
import org.springframework.messaging.support.MessageBuilder;
import org.springframework.pulsar.annotation.PulsarListener;
import org.springframework.pulsar.core.PulsarTemplate;
import org.springframework.stereotype.Component;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RestController;

/**
 * One inbound request, GET /batch, sent through the unobserved JDK client so
 * it is the trace root. /batch publishes, in order:
 *   1. 6 PulsarTemplate sends to "orders", 1 to "persistent://public/default/orders-fq"
 *   2. 6 RabbitTemplate sends on the default exchange, routing key "orders-q",
 *      then 3 on the named exchange "orders.exchange", routing key "order.created"
 *   3. 6 JmsTemplate sends to queue "orders-jms" (embedded Artemis)
 *   4. 6 sends on the in-memory DirectChannel "ordersChannel" (Spring Integration)
 * Three listeners consume "orders" (Pulsar), "orders-q" (Rabbit) and
 * "orders-jms" (JMS), each running its own SQL query per message on H2. The app
 * waits for the 18 messages, then exits, which flushes the exporter.
 *
 * lab.publish=false skips /batch and lab.listen=false drops the listeners, so
 * two instances make a publisher and a consumer service. lab.artemis-port opens
 * a TCP acceptor on the embedded Artemis, for a publisher in native mode.
 */
@SpringBootApplication
@RestController
public class App {

    private final PulsarTemplate<String> pulsar;
    private final RabbitTemplate rabbit;
    private final JmsTemplate jms;
    private final MessageChannel ordersChannel;
    private final WebServerApplicationContext ctx;
    private final boolean publish;
    private final boolean listen;

    App(PulsarTemplate<String> pulsar, RabbitTemplate rabbit, JmsTemplate jms,
            @Qualifier("ordersChannel") MessageChannel ordersChannel, WebServerApplicationContext ctx,
            @Value("${lab.publish:true}") boolean publish, @Value("${lab.listen:true}") boolean listen) {
        this.pulsar = pulsar;
        this.rabbit = rabbit;
        this.jms = jms;
        this.ordersChannel = ordersChannel;
        this.ctx = ctx;
        this.publish = publish;
        this.listen = listen;
    }

    public static void main(String[] args) {
        SpringApplication.run(App.class, args);
    }

    @GetMapping("/batch")
    String batch() throws Exception {
        for (int i = 0; i < 6; i++) {
            pulsar.send("orders", "order-" + i);
        }
        pulsar.send("persistent://public/default/orders-fq", "order-fq");
        for (int i = 0; i < 6; i++) {
            rabbit.convertAndSend("orders-q", "order-" + i);
        }
        for (int i = 0; i < 3; i++) {
            rabbit.convertAndSend("orders.exchange", "order.created", "order-" + i);
        }
        for (int i = 0; i < 6; i++) {
            jms.convertAndSend("orders-jms", "order-" + i);
        }
        for (int i = 0; i < 6; i++) {
            ordersChannel.send(MessageBuilder.withPayload("order-" + i).build());
        }
        return "done";
    }

    @EventListener(ApplicationReadyEvent.class)
    void drive(ApplicationReadyEvent event) throws Exception {
        // Unobserved JDK client, so the trace root is the inbound SERVER span.
        if (publish) {
            HttpClient http = HttpClient.newHttpClient();
            String base = "http://localhost:" + ctx.getWebServer().getPort();
            HttpResponse<String> res = http.send(HttpRequest.newBuilder(URI.create(base + "/batch")).build(),
                    HttpResponse.BodyHandlers.ofString());
            System.out.println("/batch -> " + res.statusCode() + " " + res.body());
        } else {
            System.out.println("lab: consumer ready");
        }
        if (listen) {
            boolean all = Listeners.DONE.await(60, TimeUnit.SECONDS);
            System.out.println("listeners done: " + all + ", left " + Listeners.DONE.getCount());
            // The latch drops inside the listener method, before its observation stops.
            Thread.sleep(2000);
        }
        System.exit(SpringApplication.exit(event.getApplicationContext(), () -> 0));
    }

    @Configuration
    static class Wiring {

        @Bean
        Queue ordersQueue() {
            return new Queue("orders-q");
        }

        @Bean
        Queue createdQueue() {
            return new Queue("orders-created");
        }

        @Bean
        DirectExchange ordersExchange() {
            return new DirectExchange("orders.exchange");
        }

        @Bean
        Binding createdBinding() {
            return BindingBuilder.bind(createdQueue()).to(ordersExchange()).with("order.created");
        }

        @Bean
        DirectChannel ordersChannel() {
            return new DirectChannel();
        }

        @Bean
        @ConditionalOnProperty("lab.artemis-port")
        ArtemisConfigurationCustomizer tcpAcceptor(@Value("${lab.artemis-port}") int port) {
            return config -> {
                try {
                    config.addAcceptorConfiguration("tcp", "tcp://127.0.0.1:" + port);
                } catch (Exception e) {
                    throw new IllegalStateException(e);
                }
            };
        }
    }

    @Component
    static class OrdersHandler {
        @ServiceActivator(inputChannel = "ordersChannel")
        void handle(String payload) {
            // Consumes the in-memory channel, so a send has a subscriber.
        }
    }

    @Component
    @ConditionalOnProperty(name = "lab.listen", havingValue = "true", matchIfMissing = true)
    static class Listeners {
        // 6 Pulsar "orders" + 6 Rabbit "orders-q" + 6 JMS "orders-jms".
        static final CountDownLatch DONE = new CountDownLatch(18);

        private final JdbcTemplate jdbc;

        Listeners(JdbcTemplate jdbc) {
            this.jdbc = jdbc;
        }

        // One statement per listener, so each gets its own finding and entry point.
        @PulsarListener(topics = "orders", subscriptionName = "orders-sub")
        void pulsar(String payload) {
            handle("SELECT status FROM orders WHERE id = ?", payload);
        }

        @RabbitListener(queues = "orders-q")
        void rabbit(String payload) {
            handle("SELECT id FROM orders WHERE id = ?", payload);
        }

        @JmsListener(destination = "orders-jms")
        void jms(String payload) {
            handle("SELECT COUNT(*) FROM orders WHERE id = ?", payload);
        }

        private void handle(String sql, String payload) {
            try {
                jdbc.queryForObject(sql, String.class, payload);
            } finally {
                DONE.countDown();
            }
        }
    }
}
