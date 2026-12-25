-- SCCB init testi: OV2311 benzeri I2C slave modeli (16 bit adres, okuma/yazma)
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb_sccb is end entity;

architecture sim of tb_sccb is
    signal clk : std_logic := '0';
    signal rst, start : std_logic := '0';
    signal scl_low, sda_low, busy, done, ackerr, iderr, srst : std_logic;
    signal cid : std_logic_vector(15 downto 0);
    signal scl, sda : std_logic;
    signal s_low : std_logic := '0';

    type a16_t is array (0 to 255) of std_logic_vector(15 downto 0);
    type a8_t  is array (0 to 255) of std_logic_vector(7 downto 0);
    signal wr_addr : a16_t;
    signal wr_data : a8_t;
    signal nwrites : natural := 0;
    signal streaming : std_logic := '0';
    signal ridx : unsigned(7 downto 0) := (others => '0');
    signal rword : std_logic_vector(25 downto 0);
begin
    rom : entity work.ov2311_init_rom port map (idx => ridx, word => rword);   -- beklenen liste
    clk <= not clk after 125 ns;            -- 4 MHz (simulasyon hizi icin)
    scl <= '0' when scl_low = '1' else '1';
    sda <= '0' when (sda_low = '1' or s_low = '1') else '1';

    dut : entity work.sccb_init generic map (CLK_HZ => 4_000_000, SCL_HZ => 100_000, PWR_MS => 1)
        port map (clk => clk, rst => rst, start => start, sensor_rst_n => srst,
                  scl_low => scl_low, sda_low => sda_low, sda_in => sda,
                  busy => busy, done => done, ack_error => ackerr, id_error => iderr, chip_id => cid);

    -- slave modeli
    slave : process
        variable in_tx, rw, addr_ok : boolean := false;
        variable nbit, nbyte, nw : natural := 0;
        variable sh  : std_logic_vector(7 downto 0) := (others => '0');
        variable ptr : unsigned(15 downto 0) := (others => '0');
        impure function rd(a : unsigned(15 downto 0)) return std_logic_vector is
        begin
            if a = x"300A" then return x"23"; elsif a = x"300B" then return x"11"; else return x"00"; end if;
        end function;
    begin
        wait on scl, sda;
        if sda'event and sda = '0' and scl = '1' then              -- START / tekrarli START
            in_tx := true; nbit := 0; nbyte := 0;
        elsif sda'event and sda = '1' and scl = '1' then           -- STOP
            in_tx := false;
        elsif scl'event and scl = '1' and in_tx then
            if nbit < 8 and not (nbyte > 0 and rw) then sh := sh(6 downto 0) & sda; end if;
            nbit := nbit + 1;
        elsif scl'event and scl = '0' and in_tx then
            if nbit = 8 then
                if nbyte = 0 then
                    rw := sh(0) = '1'; addr_ok := sh(7 downto 1) = "1100000";
                elsif not rw then
                    if nbyte = 1 then ptr(15 downto 8) := unsigned(sh);
                    elsif nbyte = 2 then ptr(7 downto 0) := unsigned(sh);
                    else
                        wr_addr(nw) <= std_logic_vector(ptr); wr_data(nw) <= sh; nw := nw + 1; nwrites <= nw;
                        if ptr = x"0100" then streaming <= sh(0); end if;
                        ptr := ptr + 1;
                    end if;
                end if;
                nbyte := nbyte + 1;
                if not (rw and nbyte > 1) and addr_ok then s_low <= '1' after 300 ns; else s_low <= '0' after 300 ns; end if;
            elsif nbit = 9 then
                nbit := 0;
                if rw and nbyte = 1 then sh := rd(ptr); s_low <= not sh(7) after 300 ns;    -- okuma: ilk bit
                else s_low <= '0' after 300 ns; end if;
            elsif rw and nbyte >= 1 and nbit < 8 then
                s_low <= not sh(7 - nbit) after 300 ns;
            end if;
        end if;
    end process;

    stim : process
        variable errs, nexp : natural := 0;
        variable q : std_logic_vector(25 downto 0);
    begin
        rst <= '1'; wait for 1 us; rst <= '0'; wait for 1 us;
        wait until rising_edge(clk); start <= '1'; wait until rising_edge(clk); start <= '0';
        wait until done = '1' for 2 sec;
        if done /= '1' then report "TB_SCCB: ZAMAN ASIMI"; std.env.finish; end if;
        for i in 0 to 255 loop
            ridx <= to_unsigned(i, 8); wait for 1 ns;
            q := rword;
            exit when q(25 downto 24) = "11";
            if q(25 downto 24) = "00" then
                if nexp >= nwrites or wr_addr(nexp) /= q(23 downto 8) or wr_data(nexp) /= q(7 downto 0) then
                    errs := errs + 1;
                    if errs < 5 then report "HATA: yazma " & integer'image(nexp) & " beklenen " & to_hstring(q(23 downto 8)) & "=" & to_hstring(q(7 downto 0)); end if;
                end if;
                nexp := nexp + 1;
            end if;
        end loop;
        if nexp /= nwrites then errs := errs + 1; report "HATA: yazma sayisi " & integer'image(nwrites); end if;
        if cid /= x"2311" then errs := errs + 1; report "HATA: chip id " & to_hstring(cid); end if;
        if iderr = '1' then errs := errs + 1; report "HATA: id_error"; end if;
        if ackerr = '1' then errs := errs + 1; report "HATA: ack_error"; end if;
        if srst /= '1' then errs := errs + 1; report "HATA: sensor reset birakilmadi"; end if;
        if streaming /= '1' then errs := errs + 1; report "HATA: streaming acilmadi"; end if;
        if errs = 0 then report "TB_SCCB: GECTI (chip id " & to_hstring(cid) & ", " & integer'image(nwrites) & " register yazildi)";
        else report "TB_SCCB: BASARISIZ"; end if;
        std.env.finish;
    end process;
end architecture;
