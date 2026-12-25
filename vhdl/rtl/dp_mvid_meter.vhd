-- -----------------------------------------------------------------------------
-- dp_mvid_meter
-- Asenkron saat modu icin Mvid olcer (DP TX IP ASYNC_MVID_I girisi, dpclk alani).
--   Mvid / Nvid = f_piksel / f_link_sembol
--   f_piksel = 4 * vclk (4 piksel/saat), f_link_sembol = 4 * dpclk
--   => NVID dpclk cevrimi icinde sayilan vclk cevrimi sayisi dogrudan Mvid'dir.
-- vclk alaninda serbest gray sayac; dpclk alaninda 2 FF senkron, pencere sonunda fark.
-- Kamera/ekran saati ile DP referans saati farkli osilatorlerden gelse de dogru calisir.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity dp_mvid_meter is
    generic ( NVID : natural := 32768; CW : natural := 20 );
    port (
        vclk     : in  std_logic;
        vrst     : in  std_logic;
        dpclk    : in  std_logic;
        dprst    : in  std_logic;
        mvid     : out std_logic_vector(23 downto 0);
        valid    : out std_logic
    );
end entity;

architecture rtl of dp_mvid_meter is
    signal vbin  : unsigned(CW - 1 downto 0) := (others => '0');
    signal vgray : std_logic_vector(CW - 1 downto 0) := (others => '0');
    signal s1, s2 : std_logic_vector(CW - 1 downto 0) := (others => '0');
    signal win   : natural range 0 to NVID - 1 := 0;
    signal last  : unsigned(CW - 1 downto 0) := (others => '0');
    signal first : std_logic := '1';
    signal m     : std_logic_vector(23 downto 0) := (others => '0');
    signal v     : std_logic := '0';
    attribute syn_preserve : boolean;
    attribute syn_preserve of s1, s2 : signal is true;

    function g2b(g : std_logic_vector) return unsigned is
        variable b : unsigned(g'range);
    begin
        b(g'high) := g(g'high);
        for i in g'high - 1 downto g'low loop b(i) := b(i + 1) xor g(i); end loop;
        return b;
    end function;
begin
    process(vclk)
        variable n : unsigned(CW - 1 downto 0);
    begin
        if rising_edge(vclk) then
            if vrst = '1' then vbin <= (others => '0'); vgray <= (others => '0');
            else
                n := vbin + 1;
                vbin  <= n;
                vgray <= std_logic_vector(n xor shift_right(n, 1));
            end if;
        end if;
    end process;

    process(dpclk)
        variable now : unsigned(CW - 1 downto 0);
    begin
        if rising_edge(dpclk) then
            s1 <= vgray; s2 <= s1;
            if dprst = '1' then
                win <= 0; first <= '1'; v <= '0'; m <= (others => '0'); last <= (others => '0');
            elsif win = NVID - 1 then
                win <= 0;
                now := g2b(s2);
                last <= now;
                if first = '0' then m <= std_logic_vector(resize(now - last, 24)); v <= '1'; end if;
                first <= '0';
            else
                win <= win + 1;
            end if;
        end if;
    end process;
    mvid <= m; valid <= v;
end architecture;
