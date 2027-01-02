// Time limits are for a Mac that somebody would use. GitHub's have a few virtual cores, where everything takes longer.
import os from 'node:os';
export const slack = +process.env.SLACK || (os.cpus().length < 8 ? 4 : 1); // SLACK=4 to try that out here
