-- -----------------------------------------------------------------------------
-- ov2311_mipi_top
-- Kamera tarafinin ust blogu:
--   1) acilis sirasi: iki SN65DPHY440 retimer + OV2311 sensoru I2C ile ayarlanir
--   2) MIPI CSI-2 alici + 1280x1024 kirpma + satir FIFO'su + 1280x1024@60 video
--      zamanlamasi (4 piksel/saat, 27 MHz). Cikis video, display_out'a gider.
--
-- I2C hatlari (her hatta bir i2c_master):
--   kamera hatti (cam_scl/cam_sda) : retimer 1 (0x6C) ve OV2311 (0x60), sirayla kullanilir
--   retimer 2 hatti (rt2_scl/rt2_sda): retimer 2 (0x6C)
--
-- Acilis sirasi (FSM, clk_50 alaninda):
--   BRINGUP_DISABLED           test_en = 0: retimer'lar ve sensor resette, ekran siyah
--   BRINGUP_CONFIGURE_RETIMERS iki retimer surucusune "ayarla" komutu (ayni anda)
--   BRINGUP_WAIT_RETIMERS      ikisinin de done'ini bekle
--   BRINGUP_CONFIGURE_SENSOR   OV2311 surucusune "ayarla" komutu
--   BRINGUP_WAIT_SENSOR        sensor done'ini bekle (chip ID, 158 register, akis acik)
--   BRINGUP_RUNNING            goruntu akiyor
--   test_en her 0 -> 1 gecisinde sira bastan calisir. Bir cip cevap vermese de
--   sira ilerler; hata stat_* cikislarinda gorunur.
--
-- Durum bitleri (UART):
--   stat_rt1 / stat_rt2 : 15..8 DEVICE_REV, 6 verify_error (0x09 geri okuma tutmadi),
--                         5..4 ilk I2C hatasinin kodu (01 cevap yok, 10 zaman asimi,
--                         11 hat kilitli), 3 id_error, 2 i2c_error, 1 busy, 0 done
--   stat_flags          : 0 sensor done, 1 sensor busy, 2 sensor i2c_error, 3 sensor id_error,
--                         4 fifo_overflow, 5 merger_overflow, 6 ekran kilitli, 7 test_en
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity ov2311_mipi_top is
    generic (
        CLK_HZ       : natural := 50_000_000;   -- clk_50 frekansi
        BIT_REVERSE  : boolean := false;         -- IOD bit sirasi ters ise true
        TEST_PATTERN : boolean := false;         -- true: sensorun kendi test deseni
        SCCB_HZ      : natural := 100_000;       -- SCCB saati (OV2311 400 kHz'e kadar destekler)
        RETIMER_EN   : boolean := true;          -- kartta iki SN65DPHY440 retimer var
        RT_I2C_HZ    : natural := 100_000;       -- retimer en fazla 100 kHz
        I2C_TIMEOUT_US : natural := 25_000;      -- i2c_master: bir durumda en fazla bekleme (SMBus 25 ms)
        -- retimer register degerleri (SN65DPHY440 veri sayfasi), iki retimer icin ayni
        RT_RXEQ      : std_logic_vector(7 downto 0) := x"05";   -- 0x09: saat ve veri girisi EQ 2.5 dB
        RT_LPHS      : std_logic_vector(7 downto 0) := x"00";   -- 0x0A: LP kenar 18 ns, HS saat kenari 200 ps
        RT_HSDB      : std_logic_vector(7 downto 0) := x"00";   -- 0x0B: HS veri kenarlari 200 ps
        RT_HSTX      : std_logic_vector(7 downto 0) := x"10"    -- 0x0E: HS cikis genligi 200 mV, on vurgu 1.5 dB
    );
    port (
        -- saatler / reset
        clk_50      : in    std_logic;   -- kart osilatoru 50 MHz (SCCB ve kontrol)
        pix_clk      : in    std_logic;   -- PF_CCC: 27 MHz (1280x1024@60, 4 piksel/saat)
        pll_lock     : in    std_logic;   -- PF_CCC LOCK
        rst_n        : in    std_logic;   -- kart reset butonu (aktif dusuk)
        test_en      : in    std_logic;   -- UART'tan: 1 = kamerayi ac, goruntuyu ver
        -- MIPI (PF_IOD_GENERIC_RX + MIPI_TRAINING_LITE'den)
        rx_clk       : in    std_logic;   -- RX_CLK_G, 100 MHz
        l0_rxd       : in    std_logic_vector(7 downto 0);
        l1_rxd       : in    std_logic_vector(7 downto 0);
        train_done0  : in    std_logic;
        train_done1  : in    std_logic;
        l0_lp_n, l1_lp_n : in std_logic;   -- IOD LP_DATA_N (hat 0 / hat 1)
        -- kamera kontrol pinleri
        cam_rst_n    : out   std_logic;   -- OV2311 XSHUTDOWN
        cam_scl      : inout std_logic;
        cam_sda      : inout std_logic;
        -- SN65DPHY440 retimer pinleri (RSTN acik-drenaj: '0' ya da 'Z')
        rt1_rst_n    : out   std_logic;   -- retimer 1 RSTN (I2C'si cam_scl/cam_sda)
        rt2_rst_n    : out   std_logic;   -- retimer 2 RSTN
        rt2_scl      : inout std_logic;   -- retimer 2 kendi I2C hatti
        rt2_sda      : inout std_logic;
        -- video cikisi (pix_clk alani) -> display_out
        vid_hsync    : out   std_logic;
        vid_vsync    : out   std_logic;
        vid_de       : out   std_logic;
        vid_pix      : out   std_logic_vector(95 downto 0);   -- 4 piksel x 24 bit (R=G=B), ilk piksel 95..72
        vid_vs_pulse : out   std_logic;                       -- kare basi darbesi (4 saat)
        -- durum
        led_init_done    : out std_logic;   -- sensor ayarlandi
        led_error        : out std_logic;   -- I2C / chip ID hatasi veya FIFO tasmasi
        led_camera       : out std_logic;   -- kareler geliyor (~0.5 s'de bir yanip soner)
        led_display_lock : out std_logic;   -- ekran kameraya kilitli
        -- UART ile okunacak durum bilgileri (yavas degisir; okurken iki kez okuyup ayni ise kullanin)
        stat_chip_id   : out std_logic_vector(15 downto 0);   -- 0x2311 olmali
        stat_frames    : out std_logic_vector(15 downto 0);   -- gelen kare sayisi (FE), ~60/s artar
        stat_crc_err   : out std_logic_vector(15 downto 0);   -- payload CRC hatasi
        stat_ecc_err   : out std_logic_vector(15 downto 0);   -- duzeltilemeyen baslik hatasi
        stat_ecc_fix   : out std_logic_vector(15 downto 0);   -- duzeltilen baslik hatasi
        stat_sync_err  : out std_logic_vector(15 downto 0);   -- D-PHY sync (0xB8) bulunamadi
        stat_underflow : out std_logic_vector(15 downto 0);   -- ekran tarafinda veri yetismedi
        stat_rt1       : out std_logic_vector(15 downto 0);   -- retimer 1: 15..8 DEVICE_REV, 6 verify_err, 5..4 I2C hata kodu, 3 id_err, 2 i2c_err, 1 busy, 0 done
        stat_rt2       : out std_logic_vector(15 downto 0);   -- retimer 2: ayni bitler
        stat_flags     : out std_logic_vector(7 downto 0)
            -- 0 init_done, 1 init_busy, 2 i2c_error, 3 id_error, 4 fifo_overflow,
            -- 5 merger_overflow, 6 display_locked, 7 test_en
    );
end entity;

architecture rtl of ov2311_mipi_top is
    -- kamera hatti hizi: retimer 1 ayni hatta ve en fazla 100 kHz destekler
    function camera_bus_hz return natural is
    begin
        if RETIMER_EN then
            return RT_I2C_HZ;
        else
            return SCCB_HZ;
        end if;
    end function;

    ------------------------------------------------------------------ resetler
    signal system_async_reset : std_logic;
    signal rx_async_reset     : std_logic;
    signal system_reset       : std_logic;   -- clk_50 alani
    signal pixel_reset        : std_logic;   -- pix_clk alani
    signal rx_reset           : std_logic;   -- rx_clk alani
    signal i2c_reset_n        : std_logic;
    signal camera_enable      : std_logic;   -- senkronlanmis test_en

    ---------------------------------------------------------- acilis sirasi FSM
    type bringup_state_type is (
        BRINGUP_DISABLED,
        BRINGUP_CONFIGURE_RETIMERS,
        BRINGUP_WAIT_RETIMERS,
        BRINGUP_CONFIGURE_SENSOR,
        BRINGUP_WAIT_SENSOR,
        BRINGUP_RUNNING
    );
    signal bringup_state             : bringup_state_type := BRINGUP_DISABLED;
    signal command_configure_retimers : std_logic := '0';
    signal command_configure_sensor   : std_logic := '0';
    signal retimers_enable           : std_logic;
    signal sensor_owns_camera_bus    : std_logic;

    ------------------------------------------- surucu <-> register erisim baglantilari
    -- retimer 1 surucusu
    signal retimer1_request_valid, retimer1_request_read, retimer1_register_two_bytes : std_logic;
    signal retimer1_device_address   : std_logic_vector(6 downto 0);
    signal retimer1_register_address : std_logic_vector(15 downto 0);
    signal retimer1_write_value      : std_logic_vector(7 downto 0);
    signal retimer1_request_done     : std_logic;
    signal retimer1_request_ready    : std_logic;
    signal retimer1_reset_n          : std_logic;
    signal retimer1_busy, retimer1_done, retimer1_i2c_error, retimer1_id_error, retimer1_verify_error : std_logic;
    signal retimer1_first_error      : std_logic_vector(1 downto 0);
    signal retimer1_revision         : std_logic_vector(7 downto 0);
    -- OV2311 surucusu
    signal sensor_request_valid, sensor_request_read, sensor_register_two_bytes : std_logic;
    signal sensor_device_address     : std_logic_vector(6 downto 0);
    signal sensor_register_address   : std_logic_vector(15 downto 0);
    signal sensor_write_value        : std_logic_vector(7 downto 0);
    signal sensor_request_done       : std_logic;
    signal sensor_request_ready      : std_logic;
    signal sensor_busy, sensor_done, sensor_i2c_error, sensor_id_error : std_logic;
    signal sensor_chip_id            : std_logic_vector(15 downto 0);
    -- kamera hatti register erisimi (retimer 1 ve sensor arasinda paylasilir)
    signal camera_bus_request_valid, camera_bus_request_ready, camera_bus_request_read : std_logic;
    signal camera_bus_device_address   : std_logic_vector(6 downto 0);
    signal camera_bus_register_address : std_logic_vector(15 downto 0);
    signal camera_bus_two_bytes        : std_logic;
    signal camera_bus_write_value      : std_logic_vector(7 downto 0);
    signal camera_bus_request_done     : std_logic;
    signal camera_bus_read_value       : std_logic_vector(7 downto 0);
    signal camera_bus_request_status   : std_logic_vector(1 downto 0);
    -- retimer 2 surucusu ve hatti
    signal retimer2_request_valid, retimer2_request_ready, retimer2_request_read, retimer2_register_two_bytes : std_logic;
    signal retimer2_device_address   : std_logic_vector(6 downto 0);
    signal retimer2_register_address : std_logic_vector(15 downto 0);
    signal retimer2_write_value      : std_logic_vector(7 downto 0);
    signal retimer2_request_done     : std_logic;
    signal retimer2_read_value       : std_logic_vector(7 downto 0);
    signal retimer2_request_status   : std_logic_vector(1 downto 0);
    signal retimer2_reset_n          : std_logic;
    signal retimer2_busy, retimer2_done, retimer2_i2c_error, retimer2_id_error, retimer2_verify_error : std_logic;
    signal retimer2_first_error      : std_logic_vector(1 downto 0);
    signal retimer2_revision         : std_logic_vector(7 downto 0);

    -- i2c_master komut / veri akisi baglantilari (her hat icin bir takim)
    signal camera_cmd_valid, camera_cmd_ready, camera_cmd_ten : std_logic;
    signal camera_cmd_addr   : std_logic_vector(9 downto 0);
    signal camera_cmd_wr_len, camera_cmd_rd_len : std_logic_vector(7 downto 0);
    signal camera_wd_valid, camera_wd_ready, camera_rd_valid, camera_rd_ready, camera_done : std_logic;
    signal camera_wd_data, camera_rd_data : std_logic_vector(7 downto 0);
    signal camera_status     : std_logic_vector(1 downto 0);
    signal retimer2_cmd_valid, retimer2_cmd_ready, retimer2_cmd_ten : std_logic;
    signal retimer2_cmd_addr : std_logic_vector(9 downto 0);
    signal retimer2_cmd_wr_len, retimer2_cmd_rd_len : std_logic_vector(7 downto 0);
    signal retimer2_wd_valid, retimer2_wd_ready, retimer2_rd_valid, retimer2_rd_ready, retimer2_done_pulse : std_logic;
    signal retimer2_wd_data, retimer2_rd_data : std_logic_vector(7 downto 0);
    signal retimer2_status   : std_logic_vector(1 downto 0);

    ---------------------------------------------------------------- MIPI alici
    signal count_ecc_corrected, count_ecc_uncorrectable, count_crc_error : unsigned(15 downto 0);
    signal count_frames, count_sync_error, count_underflow : unsigned(15 downto 0);
    signal fifo_overflow, merger_overflow : std_logic;
    signal fifo_overflow_sync, merger_overflow_sync : std_logic;
    signal display_locked, display_locked_sync : std_logic;
begin
    ---------------------------------------------------------------------------
    -- 1) Resetler: her saat alani icin asenkron gir, senkron cik
    ---------------------------------------------------------------------------
    system_async_reset <= (not pll_lock) or (not rst_n);
    rx_async_reset     <= system_async_reset or not (train_done0 and train_done1);

    system_reset_sync : entity work.reset_synchronizer
        port map (clk => clk_50, async_reset => system_async_reset, sync_reset => system_reset);
    pixel_reset_sync : entity work.reset_synchronizer
        port map (clk => pix_clk, async_reset => system_async_reset, sync_reset => pixel_reset);
    rx_reset_sync : entity work.reset_synchronizer
        port map (clk => rx_clk, async_reset => rx_async_reset, sync_reset => rx_reset);
    i2c_reset_n <= not system_reset;

    test_enable_sync : entity work.signal_synchronizer
        port map (clk => clk_50, async_input => test_en, sync_output => camera_enable);

    ---------------------------------------------------------------------------
    -- 2) Acilis sirasi FSM'i: suruculere komut verir
    ---------------------------------------------------------------------------
    bringup_process : process(clk_50)
    begin
        if rising_edge(clk_50) then
            command_configure_retimers <= '0';
            command_configure_sensor   <= '0';
            if system_reset = '1' or camera_enable = '0' then
                bringup_state <= BRINGUP_DISABLED;
            else
                case bringup_state is
                    when BRINGUP_DISABLED =>
                        if RETIMER_EN then
                            bringup_state <= BRINGUP_CONFIGURE_RETIMERS;
                        else
                            bringup_state <= BRINGUP_CONFIGURE_SENSOR;
                        end if;

                    when BRINGUP_CONFIGURE_RETIMERS =>
                        command_configure_retimers <= '1';
                        bringup_state              <= BRINGUP_WAIT_RETIMERS;

                    when BRINGUP_WAIT_RETIMERS =>
                        if retimer1_done = '1' and retimer2_done = '1' then
                            bringup_state <= BRINGUP_CONFIGURE_SENSOR;
                        end if;

                    when BRINGUP_CONFIGURE_SENSOR =>
                        command_configure_sensor <= '1';
                        bringup_state            <= BRINGUP_WAIT_SENSOR;

                    when BRINGUP_WAIT_SENSOR =>
                        if sensor_done = '1' then
                            bringup_state <= BRINGUP_RUNNING;
                        end if;

                    when BRINGUP_RUNNING =>
                        null;
                end case;
            end if;
        end if;
    end process;

    retimers_enable <= camera_enable when RETIMER_EN else '0';
    sensor_owns_camera_bus <= '1' when bringup_state = BRINGUP_CONFIGURE_SENSOR or
                                       bringup_state = BRINGUP_WAIT_SENSOR or
                                       bringup_state = BRINGUP_RUNNING else '0';

    ---------------------------------------------------------------------------
    -- 3) Kamera hatti: retimer 1 + OV2311, tek i2c_master
    ---------------------------------------------------------------------------
    retimer1_driver : entity work.sn65dphy440_driver
        generic map (CLK_HZ => CLK_HZ,
                     RX_EQ_CLOCK_LANE => RT_RXEQ(3 downto 2), RX_EQ_DATA_LANES => RT_RXEQ(1 downto 0),
                     LP_TX_DA_EDGE_RATE => RT_LPHS(7 downto 6), LP_TX_DB_EDGE_RATE => RT_LPHS(5 downto 4),
                     HS_CLOCK_EDGE_RATE => RT_LPHS(1 downto 0), HS_DATA_EDGE_RATE => RT_HSDB(1 downto 0),
                     HS_TX_SWING => RT_HSTX(5 downto 4), HS_TX_PRE_EMPHASIS => RT_HSTX(1 downto 0))
        port map (clk => clk_50, reset => system_reset, enable => retimers_enable,
                  command_configure => command_configure_retimers, retimer_reset_n => retimer1_reset_n,
                  i2c_request_ready => retimer1_request_ready, i2c_request_valid => retimer1_request_valid,
                  i2c_request_read => retimer1_request_read, i2c_device_address => retimer1_device_address,
                  i2c_register_address => retimer1_register_address, i2c_register_address_two_bytes => retimer1_register_two_bytes,
                  i2c_write_value => retimer1_write_value, i2c_request_done => retimer1_request_done,
                  i2c_read_value => camera_bus_read_value, i2c_request_status => camera_bus_request_status,
                  busy => retimer1_busy, done => retimer1_done, i2c_error => retimer1_i2c_error,
                  first_error_status => retimer1_first_error, id_error => retimer1_id_error,
                  verify_error => retimer1_verify_error, device_revision => retimer1_revision);

    sensor_driver : entity work.ov2311_driver
        generic map (CLK_HZ => CLK_HZ, TEST_PATTERN => TEST_PATTERN)
        port map (clk => clk_50, reset => system_reset, enable => camera_enable,
                  command_configure => command_configure_sensor, sensor_shutdown_n => cam_rst_n,
                  i2c_request_ready => sensor_request_ready, i2c_request_valid => sensor_request_valid,
                  i2c_request_read => sensor_request_read, i2c_device_address => sensor_device_address,
                  i2c_register_address => sensor_register_address, i2c_register_address_two_bytes => sensor_register_two_bytes,
                  i2c_write_value => sensor_write_value, i2c_request_done => sensor_request_done,
                  i2c_read_value => camera_bus_read_value, i2c_request_status => camera_bus_request_status,
                  busy => sensor_busy, done => sensor_done, i2c_error => sensor_i2c_error,
                  first_error_status => open, id_error => sensor_id_error, chip_id => sensor_chip_id);

    -- hat sahibi: once retimer 1, retimer'lar bitince sensor
    camera_bus_request_valid    <= sensor_request_valid    when sensor_owns_camera_bus = '1' else retimer1_request_valid;
    camera_bus_request_read     <= sensor_request_read     when sensor_owns_camera_bus = '1' else retimer1_request_read;
    camera_bus_device_address   <= sensor_device_address   when sensor_owns_camera_bus = '1' else retimer1_device_address;
    camera_bus_register_address <= sensor_register_address when sensor_owns_camera_bus = '1' else retimer1_register_address;
    camera_bus_two_bytes        <= sensor_register_two_bytes when sensor_owns_camera_bus = '1' else retimer1_register_two_bytes;
    camera_bus_write_value      <= sensor_write_value      when sensor_owns_camera_bus = '1' else retimer1_write_value;
    sensor_request_done         <= camera_bus_request_done and sensor_owns_camera_bus;
    retimer1_request_done       <= camera_bus_request_done and not sensor_owns_camera_bus;
    sensor_request_ready        <= camera_bus_request_ready and sensor_owns_camera_bus;
    retimer1_request_ready      <= camera_bus_request_ready and not sensor_owns_camera_bus;

    camera_bus_access : entity work.i2c_register_access
        port map (clk => clk_50, reset => system_reset,
                  request_valid => camera_bus_request_valid, request_ready => camera_bus_request_ready,
                  request_read => camera_bus_request_read, device_address => camera_bus_device_address,
                  register_address => camera_bus_register_address, register_address_two_bytes => camera_bus_two_bytes,
                  write_value => camera_bus_write_value, request_done => camera_bus_request_done,
                  read_value => camera_bus_read_value, request_status => camera_bus_request_status,
                  cmd_valid => camera_cmd_valid, cmd_ready => camera_cmd_ready, cmd_addr => camera_cmd_addr,
                  cmd_ten => camera_cmd_ten, cmd_wr_len => camera_cmd_wr_len, cmd_rd_len => camera_cmd_rd_len,
                  wd_valid => camera_wd_valid, wd_ready => camera_wd_ready, wd_data => camera_wd_data,
                  rd_valid => camera_rd_valid, rd_ready => camera_rd_ready, rd_data => camera_rd_data,
                  done => camera_done, status => camera_status);

    camera_bus_master : entity work.i2c_master
        generic map (input_clk => CLK_HZ, bus_clk => camera_bus_hz, tmo_us => I2C_TIMEOUT_US)
        port map (clk => clk_50, reset_n => i2c_reset_n,
                  cmd_valid => camera_cmd_valid, cmd_ready => camera_cmd_ready, cmd_addr => camera_cmd_addr,
                  cmd_ten => camera_cmd_ten, cmd_wr_len => camera_cmd_wr_len, cmd_rd_len => camera_cmd_rd_len,
                  wd_valid => camera_wd_valid, wd_ready => camera_wd_ready, wd_data => camera_wd_data,
                  rd_valid => camera_rd_valid, rd_ready => camera_rd_ready, rd_data => camera_rd_data,
                  done => camera_done, status => camera_status,
                  sda => cam_sda, scl => cam_scl);

    ---------------------------------------------------------------------------
    -- 4) Retimer 2 hatti: kendi i2c_master'i
    ---------------------------------------------------------------------------
    retimer2_driver : entity work.sn65dphy440_driver
        generic map (CLK_HZ => CLK_HZ,
                     RX_EQ_CLOCK_LANE => RT_RXEQ(3 downto 2), RX_EQ_DATA_LANES => RT_RXEQ(1 downto 0),
                     LP_TX_DA_EDGE_RATE => RT_LPHS(7 downto 6), LP_TX_DB_EDGE_RATE => RT_LPHS(5 downto 4),
                     HS_CLOCK_EDGE_RATE => RT_LPHS(1 downto 0), HS_DATA_EDGE_RATE => RT_HSDB(1 downto 0),
                     HS_TX_SWING => RT_HSTX(5 downto 4), HS_TX_PRE_EMPHASIS => RT_HSTX(1 downto 0))
        port map (clk => clk_50, reset => system_reset, enable => retimers_enable,
                  command_configure => command_configure_retimers, retimer_reset_n => retimer2_reset_n,
                  i2c_request_ready => retimer2_request_ready, i2c_request_valid => retimer2_request_valid,
                  i2c_request_read => retimer2_request_read, i2c_device_address => retimer2_device_address,
                  i2c_register_address => retimer2_register_address, i2c_register_address_two_bytes => retimer2_register_two_bytes,
                  i2c_write_value => retimer2_write_value, i2c_request_done => retimer2_request_done,
                  i2c_read_value => retimer2_read_value, i2c_request_status => retimer2_request_status,
                  busy => retimer2_busy, done => retimer2_done, i2c_error => retimer2_i2c_error,
                  first_error_status => retimer2_first_error, id_error => retimer2_id_error,
                  verify_error => retimer2_verify_error, device_revision => retimer2_revision);

    retimer2_bus_access : entity work.i2c_register_access
        port map (clk => clk_50, reset => system_reset,
                  request_valid => retimer2_request_valid, request_ready => retimer2_request_ready,
                  request_read => retimer2_request_read, device_address => retimer2_device_address,
                  register_address => retimer2_register_address, register_address_two_bytes => retimer2_register_two_bytes,
                  write_value => retimer2_write_value, request_done => retimer2_request_done,
                  read_value => retimer2_read_value, request_status => retimer2_request_status,
                  cmd_valid => retimer2_cmd_valid, cmd_ready => retimer2_cmd_ready, cmd_addr => retimer2_cmd_addr,
                  cmd_ten => retimer2_cmd_ten, cmd_wr_len => retimer2_cmd_wr_len, cmd_rd_len => retimer2_cmd_rd_len,
                  wd_valid => retimer2_wd_valid, wd_ready => retimer2_wd_ready, wd_data => retimer2_wd_data,
                  rd_valid => retimer2_rd_valid, rd_ready => retimer2_rd_ready, rd_data => retimer2_rd_data,
                  done => retimer2_done_pulse, status => retimer2_status);

    retimer2_bus_master : entity work.i2c_master
        generic map (input_clk => CLK_HZ, bus_clk => RT_I2C_HZ, tmo_us => I2C_TIMEOUT_US)
        port map (clk => clk_50, reset_n => i2c_reset_n,
                  cmd_valid => retimer2_cmd_valid, cmd_ready => retimer2_cmd_ready, cmd_addr => retimer2_cmd_addr,
                  cmd_ten => retimer2_cmd_ten, cmd_wr_len => retimer2_cmd_wr_len, cmd_rd_len => retimer2_cmd_rd_len,
                  wd_valid => retimer2_wd_valid, wd_ready => retimer2_wd_ready, wd_data => retimer2_wd_data,
                  rd_valid => retimer2_rd_valid, rd_ready => retimer2_rd_ready, rd_data => retimer2_rd_data,
                  done => retimer2_done_pulse, status => retimer2_status,
                  sda => rt2_sda, scl => rt2_scl);

    -- RSTN pinleri acik-drenaj surulur (veri sayfasi)
    rt1_rst_n <= '0' when retimer1_reset_n = '0' else 'Z';
    rt2_rst_n <= '0' when retimer2_reset_n = '0' else 'Z';

    ---------------------------------------------------------------------------
    -- 5) MIPI CSI-2 alici + kirpma + FIFO + video zamanlamasi
    ---------------------------------------------------------------------------
    receiver : entity work.csi2_rx_top
        generic map (BIT_REVERSE => BIT_REVERSE)
        port map (rx_clk => rx_clk, rx_reset => rx_reset,
                  lane0_byte => l0_rxd, lane1_byte => l1_rxd, lane0_lp_n => l0_lp_n, lane1_lp_n => l1_lp_n,
                  pix_clk => pix_clk, pix_reset => pixel_reset,
                  hsync => vid_hsync, vsync => vid_vsync, data_enable => vid_de,
                  dp_pixel_data => vid_pix, dp_pixel_valid => open, dp_vsync_pulse => vid_vs_pulse,
                  count_ecc_corrected => count_ecc_corrected, count_ecc_uncorrectable => count_ecc_uncorrectable,
                  count_crc_error => count_crc_error, count_frames => count_frames, count_sync_error => count_sync_error,
                  fifo_overflow => fifo_overflow, merger_overflow => merger_overflow,
                  display_locked => display_locked, count_resync => open, count_underflow => count_underflow,
                  count_hold_lines => open);

    ---------------------------------------------------------------------------
    -- 6) LED'ler ve UART durum bilgileri (clk_50 alanina alinir)
    ---------------------------------------------------------------------------
    fifo_overflow_to_system : entity work.signal_synchronizer
        port map (clk => clk_50, async_input => fifo_overflow, sync_output => fifo_overflow_sync);
    merger_overflow_to_system : entity work.signal_synchronizer
        port map (clk => clk_50, async_input => merger_overflow, sync_output => merger_overflow_sync);
    display_lock_to_system : entity work.signal_synchronizer
        port map (clk => clk_50, async_input => display_locked, sync_output => display_locked_sync);

    led_init_done    <= sensor_done;
    led_error        <= sensor_i2c_error or sensor_id_error or fifo_overflow_sync or merger_overflow_sync or
                        retimer1_i2c_error or retimer1_id_error or retimer1_verify_error or
                        retimer2_i2c_error or retimer2_id_error or retimer2_verify_error;
    led_camera       <= count_frames(4);
    led_display_lock <= display_locked_sync;

    stat_chip_id   <= sensor_chip_id;
    stat_frames    <= std_logic_vector(count_frames);
    stat_crc_err   <= std_logic_vector(count_crc_error);
    stat_ecc_err   <= std_logic_vector(count_ecc_uncorrectable);
    stat_ecc_fix   <= std_logic_vector(count_ecc_corrected);
    stat_sync_err  <= std_logic_vector(count_sync_error);
    stat_underflow <= std_logic_vector(count_underflow);
    stat_rt1       <= retimer1_revision & '0' & retimer1_verify_error & retimer1_first_error &
                      retimer1_id_error & retimer1_i2c_error & retimer1_busy & retimer1_done;
    stat_rt2       <= retimer2_revision & '0' & retimer2_verify_error & retimer2_first_error &
                      retimer2_id_error & retimer2_i2c_error & retimer2_busy & retimer2_done;
    stat_flags     <= camera_enable & display_locked_sync & merger_overflow_sync & fifo_overflow_sync &
                      sensor_id_error & sensor_i2c_error & sensor_busy & sensor_done;
end architecture;
