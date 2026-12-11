import {query} from '@/lib/db';
import * as db from '~/lib/db';
export function named() { query(); }
export function namespace() { db.query(); }
