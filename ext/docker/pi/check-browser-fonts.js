// Check actual pixels. A fallback box can have the same width as an emoji.
module.exports = async function checkBrowserFonts(browser) {
  const page = await browser.newPage();
  try {
    const greenPixels = await page.evaluate(() => {
      const canvas = document.createElement("canvas");
      canvas.width = canvas.height = 96;
      const ctx = canvas.getContext("2d");
      ctx.font = "64px sans-serif";
      ctx.fillText("🟢", 8, 72);
      const { data } = ctx.getImageData(0, 0, 96, 96);
      let count = 0;
      for (let i = 0; i < data.length; i += 4) {
        const green = data[i + 1];
        if (data[i + 3] > 128 && green > data[i] + 20 && green > data[i + 2] + 20) {
          count++;
        }
      }
      return count;
    });
    if (greenPixels < 500) {
      throw new Error(`Connected emoji rendered only ${greenPixels} green pixels`);
    }
  } finally {
    await page.close();
  }
};
