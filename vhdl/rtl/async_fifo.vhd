-- -----------------------------------------------------------------------------
-- async_fifo  (sentezlenebilir, gray kodlu isaretciler, first-word-fall-through)
-- Bayt saati alanindan piksel saati alanina gecis ve satir tamponu.
-- dout, empty = '0' iken gecerlidir; rd_en ile ilerler.
-- Bellek, saatli okumali basit cift portlu RAM olarak yazildi; Synplify bunu
-- dogrudan LSRAM'e yerlestirir (IP uretmeye gerek yok). A = 17 icin
-- 131072 x 33 bit = ~264 LSRAM (MPF100T: 352).
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity async_fifo is
    generic (
        W : natural := 33;
        A : natural := 9          -- derinlik = 2^A
    );
    port (
        wclk     : in  std_logic;
        wrst     : in  std_logic;
        wr_en    : in  std_logic;
        din      : in  std_logic_vector(W - 1 downto 0);
        full     : out std_logic;
        overflow : out std_logic;     -- yapiskan
        rclk     : in  std_logic;
        rrst     : in  std_logic;
        rd_en    : in  std_logic;
        dout     : out std_logic_vector(W - 1 downto 0);
        empty    : out std_logic;
        rd_level : out unsigned(A downto 0)
    );
end entity;

architecture rtl of async_fifo is
    type mem_t is array (0 to 2 ** A - 1) of std_logic_vector(W - 1 downto 0);
    signal mem : mem_t;

    function b2g(b : unsigned) return unsigned is
    begin
        return b xor shift_right(b, 1);
    end function;
    function g2b(g : unsigned) return unsigned is
        variable b : unsigned(g'range);
    begin
        b(g'high) := g(g'high);
        for i in g'high - 1 downto g'low loop b(i) := b(i + 1) xor g(i); end loop;
        return b;
    end function;

    signal wbin, wgray, rgray_w1, rgray_w2 : unsigned(A downto 0) := (others => '0');
    signal rbin, rgray, wgray_r1, wgray_r2 : unsigned(A downto 0) := (others => '0');
    signal full_i, ram_empty : std_logic;
    signal rbin_w, wbin_r  : unsigned(A downto 0);
    signal ram_q  : std_logic_vector(W - 1 downto 0);
    signal dv     : std_logic := '0';     -- ram_q'da tuketilmemis gecerli veri var
    signal fetch  : std_logic;
begin
    rbin_w <= g2b(rgray_w2);
    full_i <= '1' when (wbin - rbin_w) = 2 ** A else '0';
    full   <= full_i;

    process(wclk)
    begin
        if rising_edge(wclk) then
            if wrst = '1' then
                wbin <= (others => '0'); wgray <= (others => '0');
                rgray_w1 <= (others => '0'); rgray_w2 <= (others => '0'); overflow <= '0';
            else
                rgray_w1 <= rgray; rgray_w2 <= rgray_w1;
                if wr_en = '1' then
                    if full_i = '1' then overflow <= '1';
                    else
                        mem(to_integer(wbin(A - 1 downto 0))) <= din;
                        wbin  <= wbin + 1;
                        wgray <= b2g(wbin + 1);
                    end if;
                end if;
            end if;
        end if;
    end process;

    wbin_r    <= g2b(wgray_r2);
    ram_empty <= '1' when wbin_r = rbin else '0';
    -- cikis bos ya da bu saatte tuketiliyorsa bir sonraki kelimeyi RAM'den cek
    fetch     <= '1' when ram_empty = '0' and (dv = '0' or rd_en = '1') else '0';
    empty     <= not dv;
    dout      <= ram_q;
    rd_level  <= wbin_r - rbin + 1 when dv = '1' else wbin_r - rbin;

    process(rclk)
    begin
        if rising_edge(rclk) then
            if fetch = '1' then
                ram_q <= mem(to_integer(rbin(A - 1 downto 0)));   -- saatli okuma (LSRAM)
            end if;
            if rrst = '1' then
                rbin <= (others => '0'); rgray <= (others => '0');
                wgray_r1 <= (others => '0'); wgray_r2 <= (others => '0');
                dv <= '0';
            else
                wgray_r1 <= wgray; wgray_r2 <= wgray_r1;
                if fetch = '1' then
                    rbin  <= rbin + 1;
                    rgray <= b2g(rbin + 1);
                    dv    <= '1';
                elsif rd_en = '1' then
                    dv    <= '0';
                end if;
            end if;
        end if;
    end process;
end architecture;
