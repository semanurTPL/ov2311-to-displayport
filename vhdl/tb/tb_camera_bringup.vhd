-- -----------------------------------------------------------------------------
-- tb_camera_bringup
-- ov2311_mipi_top'un acilis sirasini ve I2C yolunu test eder (MIPI verisi yok,
-- kamera MIPI saati gondermiyor: rx_clk duruk, train_done = 0).
-- Kartta goruleni de kapsayan senaryolar (SCENARIO generic'i):
--   0 NORMAL          : iki retimer + OV2311 cevap veriyor; test_en ayar ortasinda
--                       kapatilip aciliyor, sonra bir kez daha kapatilip aciliyor
--   1 CAMERA_ABSENT   : OV2311 cevap vermiyor (NACK), retimer'lar var
--   2 CAMERA_BUS_DEAD : retimer 1 ve OV2311 cevap vermiyor (karttaki durum), retimer 2 var
--   3 SDA_STUCK_LOW   : kamera hattinda SDA hep 0
--   4 SCL_STUCK_LOW   : kamera hattinda SCL hep 0 (ornegin pull-up yok / kisa devre)
--   5 RETIMER2_ABSENT : retimer 2 cevap vermiyor
-- Her senaryoda: sira sonuna kadar gitmeli (asla takilmamali), durum bitleri
-- hatanin turunu dogru gostermeli.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb_camera_bringup is
    generic (
        SCENARIO : natural := 0
    );
end entity;

architecture sim of tb_camera_bringup is
    constant SCENARIO_NORMAL          : natural := 0;
    constant SCENARIO_CAMERA_ABSENT   : natural := 1;
    constant SCENARIO_CAMERA_BUS_DEAD : natural := 2;
    constant SCENARIO_SDA_STUCK_LOW   : natural := 3;
    constant SCENARIO_SCL_STUCK_LOW   : natural := 4;
    constant SCENARIO_RETIMER2_ABSENT : natural := 5;

    signal clk_50, pix_clk : std_logic := '0';
    signal rx_clk          : std_logic := '0';     -- kamera saat gondermiyor
    signal rst_n           : std_logic := '0';
    signal test_en         : std_logic := '0';
    signal camera_scl, camera_sda, retimer2_scl, retimer2_sda : std_logic;
    signal retimer1_rstn, retimer2_rstn, camera_shutdown_n : std_logic;
    signal retimer1_ready, retimer2_ready : std_logic;
    signal retimer1_writes, retimer2_writes : natural;
    signal retimer1_registers, retimer2_registers : std_logic_vector(2047 downto 0);
    signal sensor_writes, sensor_mismatches : natural;
    signal sensor_streaming : std_logic;
    signal sensor_power     : std_logic;
    signal retimer1_power, retimer2_power : std_logic;
    signal led_init_done, led_error, led_camera, led_display_lock : std_logic;
    signal stat_chip_id, stat_frames, stat_crc_err, stat_ecc_err, stat_ecc_fix : std_logic_vector(15 downto 0);
    signal stat_sync_err, stat_underflow, stat_rt1, stat_rt2 : std_logic_vector(15 downto 0);
    signal stat_flags : std_logic_vector(7 downto 0);
    signal finished   : boolean := false;
    signal error_count : natural := 0;

    constant SENSOR_LIST_WRITES : natural := 158;

    procedure check(condition : boolean; message : string; signal errors : inout natural) is
    begin
        if condition then
            report "  OK    " & message;
        else
            report "  HATA  " & message;
            errors <= errors + 1;
        end if;
    end procedure;
begin
    clk_50  <= not clk_50 after 10 ns when not finished;
    pix_clk <= not pix_clk after 18519 ps when not finished;

    -- kart pull-up'lari
    camera_scl <= 'H'; camera_sda <= 'H'; retimer2_scl <= 'H'; retimer2_sda <= 'H';
    retimer1_rstn <= 'H'; retimer2_rstn <= 'H';
    -- arizalar
    camera_sda <= '0' when SCENARIO = SCENARIO_SDA_STUCK_LOW else 'Z';
    camera_scl <= '0' when SCENARIO = SCENARIO_SCL_STUCK_LOW else 'Z';

    -- cipler (ariza senaryosunda "yok" olan cip hic cevap vermez)
    retimer1_power <= '0' when SCENARIO = SCENARIO_CAMERA_BUS_DEAD else retimer1_rstn;
    retimer2_power <= '0' when SCENARIO = SCENARIO_RETIMER2_ABSENT else retimer2_rstn;
    sensor_power   <= '0' when SCENARIO = SCENARIO_CAMERA_ABSENT or SCENARIO = SCENARIO_CAMERA_BUS_DEAD
                      else camera_shutdown_n;

    retimer1 : entity work.i2c_dev_model generic map (DEV => 0, ADDR => "1101100")
        port map (scl => camera_scl, sda => camera_sda, rstn => retimer1_power, ready => retimer1_ready,
                  nwrites => retimer1_writes, regs_o => retimer1_registers);
    retimer2 : entity work.i2c_dev_model generic map (DEV => 0, ADDR => "1101100")
        port map (scl => retimer2_scl, sda => retimer2_sda, rstn => retimer2_power, ready => retimer2_ready,
                  nwrites => retimer2_writes, regs_o => retimer2_registers);
    sensor : entity work.ov2311_sccb_model
        port map (scl => camera_scl, sda => camera_sda, shutdown_n => sensor_power,
                  write_count => sensor_writes, mismatch_count => sensor_mismatches, streaming => sensor_streaming);

    dut : entity work.ov2311_mipi_top
        generic map (I2C_TIMEOUT_US => 200)
        port map (clk_50 => clk_50, pix_clk => pix_clk, pll_lock => '1', rst_n => rst_n, test_en => test_en,
                  rx_clk => rx_clk, l0_rxd => x"00", l1_rxd => x"00", train_done0 => '0', train_done1 => '0',
                  l0_lp_n => '1', l1_lp_n => '1',
                  cam_rst_n => camera_shutdown_n, cam_scl => camera_scl, cam_sda => camera_sda,
                  rt1_rst_n => retimer1_rstn, rt2_rst_n => retimer2_rstn, rt2_scl => retimer2_scl, rt2_sda => retimer2_sda,
                  vid_hsync => open, vid_vsync => open, vid_de => open, vid_pix => open, vid_vs_pulse => open,
                  led_init_done => led_init_done, led_error => led_error, led_camera => led_camera,
                  led_display_lock => led_display_lock,
                  stat_chip_id => stat_chip_id, stat_frames => stat_frames, stat_crc_err => stat_crc_err,
                  stat_ecc_err => stat_ecc_err, stat_ecc_fix => stat_ecc_fix, stat_sync_err => stat_sync_err,
                  stat_underflow => stat_underflow, stat_rt1 => stat_rt1, stat_rt2 => stat_rt2, stat_flags => stat_flags);

    stimulus : process
        -- stat_flags(0) = sensor done; sira bitince (hata olsa bile) 1 olur
        procedure wait_for_bringup(limit : time) is
        begin
            if stat_flags(0) /= '1' then
                wait until stat_flags(0) = '1' for limit;
            end if;
        end procedure;
        variable writes_before : natural;
    begin
        report "== tb_camera_bringup, senaryo " & integer'image(SCENARIO);
        wait for 1 us;
        rst_n <= '1';
        wait for 2 us;
        check(camera_shutdown_n = '0' and retimer1_rstn = '0' and retimer2_rstn = '0',
              "test_en = 0: sensor kapali, iki retimer resette", error_count);

        if SCENARIO = SCENARIO_NORMAL then
            -- ayarin ortasinda test_en'i kapat / ac
            test_en <= '1';
            wait for 2 ms;
            check(stat_rt1(1) = '1', "retimer 1 ayari suruyor (busy)", error_count);
            test_en <= '0';
            wait for 200 us;
            check(camera_shutdown_n = '0' and retimer1_rstn = '0' and retimer2_rstn = '0' and stat_rt1(1 downto 0) = "00",
                  "ayar ortasinda test_en = 0: her sey resette", error_count);
            test_en <= '1';
            wait_for_bringup(400 ms);
            check(stat_flags(0) = '1', "acilis sirasi bitti", error_count);
            check(stat_chip_id = x"2311", "chip ID 0x2311 (" & to_hstring(stat_chip_id) & ")", error_count);
            check(stat_flags(3 downto 2) = "00" and stat_flags(5 downto 4) = "00", "sensor hatasiz, FIFO tasmasi yok (" & to_hstring(stat_flags) & ")", error_count);
            check(stat_rt1 = x"0101", "retimer 1: REV 0x01, hatasiz, done (" & to_hstring(stat_rt1) & ")", error_count);
            check(stat_rt2 = x"0101", "retimer 2: REV 0x01, hatasiz, done (" & to_hstring(stat_rt2) & ")", error_count);
            check(retimer1_writes = 4 and retimer2_writes = 4, "iki retimer'a 4'er register yazildi", error_count);
            check(retimer1_registers(8 * 9 + 7 downto 8 * 9) = x"05" and retimer1_registers(8 * 14 + 7 downto 8 * 14) = x"10",
                  "retimer 1: 0x09 = 0x05, 0x0E = 0x10", error_count);
            check(sensor_writes = SENSOR_LIST_WRITES and sensor_mismatches = 0,
                  "sensore 158 register sirayla ve dogru yazildi (" & integer'image(sensor_writes) & " yazma, " &
                  integer'image(sensor_mismatches) & " uyusmazlik)", error_count);
            check(sensor_streaming = '1' and camera_shutdown_n = '1', "sensor akista, XSHUTDOWN = 1", error_count);
            check(to_x01(retimer1_rstn) = '1' and to_x01(retimer2_rstn) = '1', "retimer RSTN'leri birakildi (Z, pull-up)", error_count);
            check(led_init_done = '1' and led_error = '0', "LED: init_done yanik, hata sonuk", error_count);
            check(stat_frames = x"0000" and led_display_lock = '0' and stat_sync_err = x"0000",
                  "MIPI saati yok: kare 0, ekran kilitsiz, takilma yok", error_count);
            -- ikinci kapat / ac: bastan tekrar
            writes_before := sensor_writes;
            test_en <= '0';
            wait for 100 us;
            check(sensor_streaming = '0' and camera_shutdown_n = '0', "test_en = 0: sensor kapandi", error_count);
            test_en <= '1';
            wait for 1 us;
            wait_for_bringup(400 ms);
            check(stat_flags(0) = '1' and stat_chip_id = x"2311" and sensor_writes = writes_before + SENSOR_LIST_WRITES and
                  sensor_mismatches = 0 and stat_rt1 = x"0101" and stat_rt2 = x"0101",
                  "yeniden acilista ayar bastan ve hatasiz yapildi", error_count);

        else
            test_en <= '1';
            wait_for_bringup(400 ms);
            check(stat_flags(0) = '1', "acilis sirasi takilmadan sonuna kadar gitti", error_count);
            check(led_error = '1', "hata LED'i yanik", error_count);
            case SCENARIO is
                when SCENARIO_CAMERA_ABSENT =>
                    check(stat_rt1 = x"0101" and stat_rt2 = x"0101", "retimer'lar hatasiz", error_count);
                    check(stat_flags(2) = '1' and stat_flags(3) = '1', "sensor: I2C hatasi ve kimlik hatasi", error_count);
                    check(stat_chip_id = x"FFFF", "chip ID FFFF (cevap yok)", error_count);
                when SCENARIO_CAMERA_BUS_DEAD =>
                    check(stat_rt1 = x"FF1D", "retimer 1: FF1D = cevap yok (kod 01), kimlik ve I2C hatasi, done (" & to_hstring(stat_rt1) & ")", error_count);
                    check(stat_rt2 = x"0101", "retimer 2 hatasiz (" & to_hstring(stat_rt2) & ")", error_count);
                    check(stat_flags(2) = '1' and stat_chip_id = x"FFFF", "sensor: I2C hatasi, chip ID FFFF", error_count);
                when SCENARIO_SDA_STUCK_LOW | SCENARIO_SCL_STUCK_LOW =>
                    check(stat_rt1(5) = '1' and stat_rt1(2) = '1' and stat_rt1(0) = '1',
                          "retimer 1: hata kodu 10/11 (zaman asimi / hat kilitli), done (" & to_hstring(stat_rt1) & ")", error_count);
                    check(stat_rt2 = x"0101", "retimer 2 etkilenmedi (" & to_hstring(stat_rt2) & ")", error_count);
                    check(stat_flags(2) = '1', "sensor: I2C hatasi", error_count);
                when SCENARIO_RETIMER2_ABSENT =>
                    check(stat_rt2 = x"FF1D", "retimer 2: FF1D = cevap yok (" & to_hstring(stat_rt2) & ")", error_count);
                    check(stat_rt1 = x"0101", "retimer 1 hatasiz", error_count);
                    check(stat_chip_id = x"2311" and sensor_writes = SENSOR_LIST_WRITES and sensor_mismatches = 0,
                          "sensor yine de ayarlandi", error_count);
                when others =>
                    null;
            end case;
        end if;

        wait for 1 us;
        if error_count = 0 then
            report "TB_CAMERA_BRINGUP senaryo " & integer'image(SCENARIO) & ": GECTI";
        else
            report "TB_CAMERA_BRINGUP senaryo " & integer'image(SCENARIO) & ": BASARISIZ (" & integer'image(error_count) & " hata)";
        end if;
        finished <= true;
        wait;
    end process;
end architecture;
