package com.selfmusic.backend.common;

import com.selfmusic.backend.admin.TrafficAdminController;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.mock.web.MockHttpServletRequest;
import org.springframework.mock.web.MockHttpServletResponse;
import org.springframework.security.authentication.UsernamePasswordAuthenticationToken;
import org.springframework.security.core.context.SecurityContextHolder;

import java.util.Arrays;
import java.util.List;
import java.util.Map;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.Mockito.*;

class ServerTrafficTest {
    private final JdbcTemplate jdbc = mock(JdbcTemplate.class);
    private final ServerTrafficService traffic = new ServerTrafficService(jdbc);

    @AfterEach
    void clearAuth() {
        SecurityContextHolder.clearContext();
    }

    @Test
    void syncDirectionsAndOriginsStaySeparate() throws Exception {
        var filter = new TrafficStatsFilter();
        filter.setServerTraffic(traffic);
        SecurityContextHolder.getContext().setAuthentication(
                UsernamePasswordAuthenticationToken.authenticated("phone", null, List.of()));
        for (int i = 0; i < 2; i++) {
            var request = new MockHttpServletRequest("POST", "/api/v1/sync/push");
            request.addHeader("X-Client-Id", "untrusted");
            request.setContent(new byte[100]);
            filter.doFilter(request, new MockHttpServletResponse(),
                    (req, resp) -> resp.getOutputStream().write(new byte[12]));
        }
        traffic.record("transcode_origin", "phone", 99);
        traffic.record("embed_restore", "phone", 101);
        traffic.flush();
        traffic.flush();
        var captor = org.mockito.ArgumentCaptor.<List<Object[]>>captor();
        verify(jdbc).batchUpdate(contains("server_traffic_daily"), captor.capture());
        var groups = captor.getValue().stream().map(row -> Arrays.asList(row).subList(1, row.length)).toList();
        assertThat(groups).containsExactlyInAnyOrder(
                List.of("sync", "phone", "down", "client", "declared", "push", 200L, 2L),
                List.of("sync", "phone", "up", "client", "observed", "push", 24L, 2L),
                List.of("transcode_origin", "phone", "down", "source", "observed", "transcode", 99L, 1L),
                List.of("embed_up", "phone", "up", "source", "declared", "embedRestore", 101L, 1L));
    }

    @Test
    void responsePreservesLegacyTotalsAndUnknownDimensions() {
        var service = mock(ServerTrafficService.class);
        when(service.daily(365)).thenReturn(List.of(
                Map.of("day", "2026-01-01", "kind", "sync", "bytes", 3L, "measurement", "legacy", "direction", "unknown"),
                Map.of("day", "2026-01-01", "kind", "sync", "bytes", 7L, "measurement", "observed", "direction", "up")));
        var data = new TrafficAdminController(service).traffic(999).getData();
        assertThat(data).containsEntry("observer", "server").containsEntry("totals", Map.of("sync", 10L));
        assertThat((List<?>) data.get("items")).hasSize(2);
        var first = (Map<?, ?>) ((List<?>) data.get("items")).getFirst();
        assertThat(first.get("direction")).isEqualTo("unknown");
    }
}
